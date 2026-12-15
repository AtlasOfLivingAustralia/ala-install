# Container matrix

Deploys a few playbooks into fresh Ubuntu containers, once per ansible-core version, to see whether a change to the roles still works on every supported pair before it reaches a real host.

| | Ubuntu 22.04 | Ubuntu 24.04 | Ubuntu 26.04 |
|---|---|---|---|
| ansible-core 2.17.3 (ansible 10.3.0) | logger, collectory, geoserver | logger, collectory, geoserver | skipped: 2.17 cannot manage Python 3.14 |
| ansible-core 2.21.7 (ansible 14.7.0) | logger, collectory, geoserver | logger, collectory, geoserver | logger, collectory, geoserver |

- `logger`: `logger-standalone.yml`, logger-service as an exec jar with mysql and nginx.
- `collectory`: `collectory-standalone.yml`, collectory behind nginx, as a war in tomcat9 on 22.04 and as an exec jar from 24.04 on (Tomcat 10 only runs Jakarta webapps; the ALA wars are javax), with `ssl=true` and `force_https=true`, with mysql and i18n; variables written as INI strings like a generated inventory.
- `geoserver`: `geoserver.yml`, the geoserver war in tomcat behind nginx. The role waits until GeoServer answers, so this cell also fails when tomcat cannot run the war: GeoServer 2.x is a javax webapp for Tomcat 9, GeoServer 3 a Jakarta one for Tomcat 10, the only Tomcat from Ubuntu 24.04 on.

The inventories use example.org and need nothing from any portal.

The containers resolve the plays' hostnames to themselves, so a role that waits for its own URL reaches it.

A play can finish while the webapp it deployed does not start (a war tomcat cannot run, a jar that exits). So an inventory names a URL in a `# check-url: <url>` line, and after the play the cell asks it for up to ten minutes: a 404, a 5xx or no answer fails the cell (rc=3 in its log). Services that cannot start without CAS (collectory, and most ALA webapps) have no check-url: that needs a deploy with CAS first. `KEEP=1` keeps the containers of failed cells to look inside.

Each cell is one partial deploy, the way ALA deploys one service at a time, not a whole portal. A play called `name` is `name.yml` in this folder or, if there is none, `ansible/name-standalone.yml` or `ansible/name.yml`, deployed with `inventories/name.ini`. To add a service, add its inventory here (and a play only if it has no standalone playbook).

## Run it

```bash
ansible/tests/container-matrix/run.sh
```

It needs docker (the containers run systemd, so they are privileged), python3 with venv, and curl. The first run creates one venv per ansible-core version and downloads the artifacts from the ALA Nexus into the cache (GeoServer downloads its own war); later runs reuse both. The artifacts are copied into each container and read with a `file://` `maven_repo_url`, so a host firewall between the containers and the host does not matter. MySQL and PostgreSQL keep their data on tmpfs, because on a slow disk initialising MySQL alone can take an hour, and dpkg runs with `force-unsafe-io`, because its fsync of every unpacked file made one JDK take half an hour. Stopping the run (Ctrl-C, or aborting the CI build) stops the cells and removes their containers.

Choose a subset with environment variables:

```bash
VERSIONS=2.21.7 DISTROS=26.04 PLAYS=collectory ansible/tests/container-matrix/run.sh
```

`run.sh -h` lists them all (`JOBS`, `CACHE`, `OUT`, `MAVEN_UPSTREAM`...).

## Results

`OUT` (by default `./container-matrix-results`) gets one log per cell, `summary.txt` with a `PASS`, `FAIL` or `SKIP` line each, and `junit.xml` with one test per cell.

The exit code is 0 when every cell passes, 2 when some cell fails, and 1 when the harness itself could not run (no docker, a download failed). A CI job can mark the build unstable on 2 and failed on 1.

## Pinned versions

The ansible bundles and the container images (by digest) are pinned at the top of `run.sh`, so a run only changes when the roles change. To try a new ansible-core or Ubuntu release, add it to the `BUNDLE` or `IMAGE` table there.
