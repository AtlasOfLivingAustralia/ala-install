#!/usr/bin/env bash
# Deploys a few ala-install playbooks into fresh Ubuntu containers, once per
# ansible-core version, and reports which cells pass. See README.md.
#
# Needs: bash, docker (privileged containers with systemd), python3 with venv,
# curl. No inventories of any portal: the ones here use example.org.
#
# Exit codes: 0 all cells passed, 2 some cell failed (a CI job can mark the
# build UNSTABLE on 2), 1 the harness itself could not run.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ANSIBLE_DIR=$(cd "$HERE/../.." && pwd)

# ansible-core version -> the ansible package that bundles it (pinned)
declare -A BUNDLE=( [2.17.3]=10.3.0 [2.21.7]=14.7.0 )
# Ubuntu release -> container image (pinned by digest)
declare -A IMAGE=(
  [22.04]=geerlingguy/docker-ubuntu2204-ansible@sha256:89a59bc9ce8a0653e2451ab75ad991cae2cf4e9d76d582c37407f3a3cb7cd179
  [24.04]=geerlingguy/docker-ubuntu2404-ansible@sha256:178626f57e1bb38adcf5c16f86c2c6cc48ad104defdac2d1b1fdd2d0fc09e80d
  [26.04]=geerlingguy/docker-ubuntu2604-ansible@sha256:a3f7e807e25d4a65f525fed3be030c99ca2950426a675a76e409e07511fa39dc
)
# A play is one partial deploy, like the ones ALA runs: <name>.yml in this
# folder, or else ansible/<name>-standalone.yml, with inventories/<name>.ini.
playbook() {
  local f
  for f in "$HERE/$1.yml" "$ANSIBLE_DIR/$1-standalone.yml" "$ANSIBLE_DIR/$1.yml"; do
    [[ -f $f ]] && { echo "$f"; return; }
  done
  echo "$ANSIBLE_DIR/$1-standalone.yml"
}
# artifacts the plays download: cached once, copied into each container and
# read from there with a file:// maven_repo_url (no network, no firewall rule).
# The geoserver role downloads its war from geoserver_war_url instead.
ARTIFACTS=(
  au/org/ala/logger-service/4.5.0/logger-service-4.5.0-exec.jar
  au/org/ala/collectory/6.3.0/collectory-6.3.0.war
  au/org/ala/collectory/6.3.0/collectory-6.3.0-exec.jar
)
# the plays' hostnames, so that a role that waits for its own URL reaches it
TEST_HOSTS=(logger.example.org collections.example.org geoserver.example.org)
ADD_HOSTS=(); for h in "${TEST_HOSTS[@]}"; do ADD_HOSTS+=(--add-host "$h:127.0.0.1"); done

VERSIONS=${VERSIONS:-"2.17.3 2.21.7"}
DISTROS=${DISTROS:-"22.04 24.04 26.04"}
PLAYS=${PLAYS:-"logger collectory geoserver"}
JOBS=${JOBS:-3}
KEEP=${KEEP:-0}
CACHE=${CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ala-install-container-matrix}
OUT=${OUT:-$PWD/container-matrix-results}
MAVEN_UPSTREAM=${MAVEN_UPSTREAM:-https://nexus.ala.org.au/repository/public}
PYTHON=${PYTHON:-python3}
PREFIX=${PREFIX:-aimatrix-$$}

usage() {
  cat <<EOF
Usage: $0 [-h]
Environment (defaults in brackets):
  VERSIONS  ansible-core versions        [$VERSIONS]  (known: ${!BUNDLE[*]})
  DISTROS   Ubuntu releases              [$DISTROS]
  PLAYS     plays to deploy              [$PLAYS]  (available: $(cd "$HERE/inventories" && ls *.ini | sed 's/\.ini$//' | tr '\n' ' '))
  JOBS      cells run at the same time   [$JOBS]
  CACHE     venvs and artifacts cache    [$CACHE]
  OUT       logs, summary.txt, junit.xml [$OUT]
  KEEP      1 keeps the containers of failed cells, to look inside [$KEEP]
Cells whose ansible-core does not support the target's Python are skipped
(2.17 cannot manage Ubuntu 26.04, which ships Python 3.14).
EOF
}
[[ ${1:-} == -h || ${1:-} == --help ]] && { usage; exit 0; }

die() { echo "ERROR: $*" >&2; exit 1; }
command -v docker >/dev/null || die "docker not found"
docker info >/dev/null 2>&1 || die "cannot talk to the docker daemon"
mkdir -p "$CACHE" "$OUT" || die "cannot create $CACHE or $OUT"
rm -f "$OUT"/*.log "$OUT"/summary.txt "$OUT"/junit.xml

# --- venvs, one per ansible-core version, reused between runs ---
for v in $VERSIONS; do
  [[ -n ${BUNDLE[$v]:-} ]] || die "unknown ansible-core $v (known: ${!BUNDLE[*]})"
  venv=$CACHE/venv-$v
  if ! "$venv/bin/ansible" --version 2>/dev/null | grep -q "core $v\]"; then
    echo "Creating $venv"
    rm -rf "$venv"
    "$PYTHON" -m venv "$venv" &&
      "$venv/bin/pip" install -q --upgrade pip &&
      "$venv/bin/pip" install -q "ansible==${BUNDLE[$v]}" "ansible-core==$v" ||
      die "cannot create the venv for ansible-core $v"
  fi
done

# --- artifacts: fetched once ---
for a in "${ARTIFACTS[@]}"; do
  for f in "$a" "$a.md5" "$a.sha1"; do
    [[ -s $CACHE/maven/$f ]] && continue
    mkdir -p "$(dirname "$CACHE/maven/$f")"
    echo "Downloading $f"
    curl -fsSL --retry 3 -o "$CACHE/maven/$f.part" "$MAVEN_UPSTREAM/$f" &&
      mv "$CACHE/maven/$f.part" "$CACHE/maven/$f" || die "cannot download $MAVEN_UPSTREAM/$f"
  done
  (cd "$CACHE/maven" && [[ $(md5sum < "$a" | cut -d' ' -f1) == $(cut -d' ' -f1 < "$a.md5") ]]) ||
    { rm -f "$CACHE/maven/$a"; die "checksum mismatch for $a (removed, run again)"; }
done

cleanup() {
  [[ $KEEP == 1 && -z ${ABORTED:-} ]] && return   # the failed cells' containers stay
  # twice: a docker run killed by an abort may still have its container created
  # by the daemon after the first pass
  local i
  for i in 1 2; do
    docker ps -aq --filter "name=^$PREFIX-" | xargs -r docker rm -f >/dev/null
    [[ $i == 1 ]] && sleep 5
  done
}
killtree() { local c; for c in $(pgrep -P "$1"); do killtree "$c"; done; kill -TERM "$1" 2>/dev/null; }
aborted() {
  trap - INT TERM
  ABORTED=1
  echo "Aborted: stopping the running cells" >&2
  for c in $(pgrep -P $$); do killtree "$c"; done   # cells and their ansible-playbook
  exit 1                                            # the EXIT trap removes the containers
}
trap cleanup EXIT
trap aborted INT TERM

# --- one cell: fresh container, one playbook, one ansible-core ---
# HTTP status of a URL from inside a container (python3 is there; curl may not be)
HTTP_STATUS='
import ssl, sys, urllib.error, urllib.request
try:
    print(urllib.request.urlopen(sys.argv[1], timeout=10, context=ssl._create_unverified_context()).status)
except urllib.error.HTTPError as e:
    print(e.code)
except Exception:
    print("000")'

cell() {
  local v=$1 d=$2 p=$3
  local name=$PREFIX-${v//./}-${d//./}-$p log=$OUT/$v-$d-$p.log work
  work=$(mktemp -d)
  # databases on tmpfs: on a slow disk, mysqld --initialize alone can take an hour
  docker run -d --name "$name" --privileged --cgroupns=host "${ADD_HOSTS[@]}" \
    -v /sys/fs/cgroup:/sys/fs/cgroup:rw -e ANSIBLE_UNSAFE_WRITES=1 \
    --tmpfs /var/lib/mysql:rw,exec,size=2g --tmpfs /var/lib/postgresql:rw,exec,size=2g \
    "${IMAGE[$d]}" >/dev/null 2>"$log" ||
    { echo "FAIL $v $d $p container did not start" >"$work/result"; cat "$work/result"; rm -rf "$work"; return; }
  # wait for systemd, then undo what the image does for its own use
  for _ in $(seq 30); do docker exec "$name" systemctl is-system-running 2>/dev/null | grep -qE 'running|degraded' && break; sleep 2; done
  # dpkg fsyncs every file it unpacks: on a slow disk one JDK takes half an hour.
  # A throwaway container does not need that, so let it skip the fsyncs.
  docker exec "$name" sh -c 'mkdir -p /usr/share/man/man1 /data /etc/ssl/la; rm -f /usr/sbin/policy-rc.d;
    echo force-unsafe-io > /etc/dpkg/dpkg.cfg.d/90-container-matrix-unsafe-io;
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=collections.example.org \
      -keyout /etc/ssl/la/collectory.key -out /etc/ssl/la/collectory.pem >/dev/null 2>&1' >>"$log" 2>&1
  docker cp "$CACHE/maven" "$name:/opt/maven-cache" >>"$log" 2>&1
  sed "s/@HOST@/$name/" "$HERE/inventories/$p.ini" >"$work/inventory.ini"
  ln -s "$ANSIBLE_DIR/group_vars" "$work/group_vars"
  : >"$work/ansible.cfg"   # defaults only, not the caller's ~/.ansible.cfg
  local start=$SECONDS rc
  (cd "$ANSIBLE_DIR" &&
    ANSIBLE_COLLECTIONS_PATH=/nonexistent ANSIBLE_ROLES_PATH=$ANSIBLE_DIR/roles \
    ANSIBLE_LIBRARY=$ANSIBLE_DIR/library ANSIBLE_HOST_KEY_CHECKING=false ANSIBLE_NOCOLOR=1 \
    ANSIBLE_CONFIG=$work/ansible.cfg \
    "$CACHE/venv-$v/bin/ansible-playbook" -i "$work/inventory.ini" \
      -e "maven_repo_url=file:///opt/maven-cache" "$(playbook "$p")") >>"$log" 2>&1
  rc=$?
  local secs=$((SECONDS - start)) recap first url code=
  recap=$(grep -E ' ok=[0-9]+' "$log" | tail -1 | tr -s ' ' | sed 's/^ //')
  # the fatal that stopped the play is the last one; earlier ones may be ignored
  first=$(grep -E '^fatal:|^\[ERROR\]|^ERROR!' "$log" | tail -1 | cut -c1-300)
  # a deployed webapp that does not start still lets the play finish: an inventory
  # may name a URL with "# check-url: <url>" that must answer (not 404, 5xx or nothing)
  url=$(sed -n 's/^# check-url: *//p' "$HERE/inventories/$p.ini")
  if ((rc == 0)) && [[ -n $url ]]; then
    for _ in $(seq 60); do
      code=$(docker exec "$name" python3 -c "$HTTP_STATUS" "$url" 2>/dev/null)
      [[ $code =~ ^[1-4][0-9][0-9]$ && $code != 404 ]] && break
      sleep 10
    done
    echo "check-url $url: HTTP $code" >>"$log"
    [[ $code =~ ^[1-4][0-9][0-9]$ && $code != 404 ]] || { rc=3; first="$url answered HTTP $code after the play"; }
  fi
  if ((rc == 0)); then echo "PASS $v $d $p ${secs}s | ${code:+HTTP $code | }$recap"; else echo "FAIL $v $d $p ${secs}s rc=$rc | $first"; fi >"$work/result"
  cat "$work/result"
  if ((rc != 0)) && [[ $KEEP == 1 ]]; then
    echo "kept container $name" >>"$log"
  else
    docker rm -f "$name" >/dev/null 2>&1
  fi
  rm -rf "$work"
}

# --- run the matrix ---
declare -a CELLS=()
for v in $VERSIONS; do for d in $DISTROS; do for p in $PLAYS; do
  [[ -n ${IMAGE[$d]:-} ]] || die "unknown Ubuntu release $d (known: ${!IMAGE[*]})"
  [[ -f $HERE/inventories/$p.ini && -f $(playbook "$p") ]] || die "play $p needs inventories/$p.ini and $p.yml here or ansible/$p-standalone.yml"
  if [[ $v == 2.17.* && $d == 26.04 ]]; then echo "SKIP $v $d $p (Python 3.14 target)" >>"$OUT/summary.txt"; continue; fi
  CELLS+=("$v $d $p")
done; done; done

echo "Running ${#CELLS[@]} cells, $JOBS at a time; logs in $OUT"
for c in "${CELLS[@]}"; do
  while (($(jobs -rp | wc -l) >= JOBS)); do wait -n; done
  cell $c >>"$OUT/summary.txt" &
done
wait

sort -k2,4 "$OUT/summary.txt" -o "$OUT/summary.txt"
cat "$OUT/summary.txt"

# junit, so Jenkins can show one test per cell
{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo "<testsuite name=\"ala-install container matrix\" tests=\"$(grep -c . "$OUT/summary.txt")\" failures=\"$(grep -c '^FAIL' "$OUT/summary.txt")\" skipped=\"$(grep -c '^SKIP' "$OUT/summary.txt")\">"
  while read -r status v d p rest; do
    esc=$(printf '%s' "$rest" | sed 's/&/\&amp;/g;s/</\&lt;/g;s/>/\&gt;/g;s/"/\&quot;/g')
    printf '  <testcase classname="ansible-core-%s" name="ubuntu-%s %s">' "$v" "$d" "$p"
    case $status in
      FAIL) printf '<failure message="%s"/>' "$esc" ;;
      SKIP) printf '<skipped message="%s"/>' "$esc" ;;
    esac
    echo '</testcase>'
  done <"$OUT/summary.txt"
  echo '</testsuite>'
} >"$OUT/junit.xml"

grep -q '^FAIL' "$OUT/summary.txt" && exit 2
exit 0
