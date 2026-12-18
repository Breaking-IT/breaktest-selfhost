# BreakTest Self-Hosted Runtime

This repository contains the public deployment bundle for running BreakTest from prepared Docker images. It does not contain application source code.

> **Note:** This repository is a generated release artifact. Its content is
> maintained in the BreakTest source repository (`deploy/selfhost/`) and
> published here by the release pipeline, one commit per release. Direct
> commits or pull requests against this repository will be overwritten by the
> next release — please report issues to BreakTest support instead.

## Move from MongoDB to the embedded store

From this release the backend keeps metadata and files in an embedded store in
the `backend_data` volume; MongoDB is no longer part of BreakTest. New
installations start on it. An installation created before it moves once:

```bash
./migrate-to-sqlite.sh
```

The script updates this bundle, pulls the new images, checks that MongoDB is
reachable, that every TimescaleDB result has been copied to BreakTest DB and
that there is enough disk space, then stops BreakTest, writes a MongoDB backup
to `backups/mongodb-before-sqlite-<time>.archive.gz`, copies everything to the
embedded store, stops MongoDB, sets `BREAKTEST_STORE=sqlite` in `config.env`
and starts the new release. Downtime is the time of the backup and the copy.
`./start.sh` and `./upgrade.sh` refuse an installation that has not moved, and
change nothing.

If a step fails before the switch, MongoDB is unchanged and the script prints
how to start the previous release again. The MongoDB volume is kept; the
script prints the command to delete it once you are satisfied.

## Requirements

- Docker Engine
- Docker Compose v2, or `docker-compose`
- `openssl`
- Network access to `https://breaktest.io` for pairing and startup validation

## Services and storage

A new installation runs Traefik, the frontend, the backend, BreakTest
DB and the local load generator. Test results and synthetic monitoring are
stored in BreakTest DB, which is always enabled (`BREAKTEST_DB_ENABLED=true`).

The server and migration images use the same `BREAKTEST_DB_VERSION`.
`BREAKTEST_DB_SOURCE_VERSION` in version.env identifies the upstream release tag for
the published pair. No source checkout is needed. Keep the existing results
volume and admin token on upgrade. The source change itself requires no
conversion of BreakTest DB results.

TimescaleDB, pg-proxy and the local Grafana are only used by installations that
already ran them. They are controlled by `TIMESCALEDB_ENABLED`:

- `./install.sh` writes `TIMESCALEDB_ENABLED=false`; these services are not
  started and no PostgreSQL, pg-proxy or Grafana settings are written.
- An existing `config.env` without the setting keeps TimescaleDB when it has a
  `POSTGRES_PASSWORD`: `./start.sh` and `./upgrade.sh` write
  `TIMESCALEDB_ENABLED=true` and add the `timescaledb` Compose profile, so the
  services keep running while the backend copies their data to BreakTest DB.
- Grafana is only started with `TIMESCALEDB_ENABLED=true`; with TimescaleDB
  disabled, `GRAFANA_ENABLED=true` is ignored with a warning.

### Automatic copy to BreakTest DB

With TimescaleDB enabled, the `results-migration` service copies the existing
data to BreakTest DB in the background. No command is needed. For each customer
it:

1. switches the customer to BreakTest DB, so new tests are stored there. Every
   customer is switched once, before any history is copied; a customer an
   administrator switches back afterwards stays on TimescaleDB;
2. copies every finished test, verifies it row by row and then reads it from
   BreakTest DB. Until then the test keeps reading TimescaleDB;
3. moves Synthetic Monitoring. New runs are held back while the history is
   copied. Customers with active monitors switch in the last minutes of an hour:
   their monitors pause until the finished hours are copied, then resume on
   BreakTest DB. When a run continues past the hour, the next attempt pauses
   10 minutes earlier (at most 30 minutes before the hour). One pause lasts at
   most `MIGRATION_MONITORING_PAUSE_LIMIT_SECONDS` (default 3600), waiting for
   runs and copying together. After four attempts that did not fit, the switch
   is tried once a day and the Customers page shows why; shorter monitors,
   disabling long ones for an hour, or a higher limit let it finish. The pause
   is a lease the service renews, never past that limit: if the service stops,
   monitors resume within five minutes.

TimescaleDB is only read. The copy resumes after a restart. The disk reserve is
5% of the BreakTest DB disk, at least 5 GiB: a test copy starts only with twice
the reserve free, and stops (to retry later) as soon as free space falls below
the reserve, so live tests keep room. A test that changed while it was copied is
retried within minutes; a test refused for a reason in its data is retried by
the next release and keeps reading TimescaleDB. One such refusal is repaired by
the backend, hourly while TimescaleDB runs: a test whose raw samples outnumber
its summary, because finalizations before 26.11 left out the samples of its
first second. The backend summarizes it again from its samples, keeping its log
summary and SLO verdict, and the copy's next pass takes it. After a pass the service checks hourly for tests
that were still running. SuperAdmins see the progress, and any test that was not
copied with the reason, on the Customers page. A customer shows *Needs
attention* while a finished test cannot be copied (its results are only in
TimescaleDB), so do not turn TimescaleDB off then. Work files are kept in
`.results-migration` under the BreakTest DB data path, removed after each
verified test, and left out of `full_backup.sh`. After a restart the service
first removes what an interrupted copy left: its work files, bundles it was
publishing and monitoring segments it had not published.

### Turning TimescaleDB off

When the copy has finished for every customer (the Customers page says *Done*),
the next `./start.sh` run in a terminal asks once whether to stop running
TimescaleDB, pg-proxy and Grafana. Answering yes sets `TIMESCALEDB_ENABLED=false`
in `config.env`, removes those containers and the copy service, and restarts
BreakTest without them: the installation is migrated. Answering no sets
`TIMESCALEDB_RETIREMENT_DECLINED=true` and it is not asked again; setting
`TIMESCALEDB_ENABLED=false` yourself works at any time. An unattended start
(upgrade, systemd) never waits for an answer and only prints how to do it. While
any customer still needs attention, nothing is asked, because some results are
only in TimescaleDB.

Nothing is deleted. The TimescaleDB data stays in the `<project>_timescaledb_data`
volume (or `POSTGRES_DATA_PATH`), and `TIMESCALEDB_ENABLED=true` brings it back.
Remove it yourself, after a backup, once you no longer need it.

After TimescaleDB is turned off (`TIMESCALEDB_ENABLED=false`), copied tests are
read, backed up, cleared by retention and deleted from their BreakTest DB copy.
Restoring a backup of a copied test makes the restored data the test's own.
Clearing raw requests or errors of a copied test, by hand or by retention, clears
them in TimescaleDB and in the copy.

## Install

Run the guided installer:

```bash
./install.sh
```

The installer asks for:

- HTTP port
- TLS mode: `disabled`, `letsencrypt`, or `external`. `letsencrypt` asks for
  the HTTPS port and email address; `external` is for an upstream proxy that
  terminates HTTPS and forwards HTTP to this stack
- The public URL users and remote load generators use to reach BreakTest, with
  detected local IP addresses offered as choices
- Service timezone, prefilled from the host machine when detectable

A local load generator is always included. It is labeled `Local` and allowed to
run synthetic monitoring. Container mode is preferred because each JMeter or K6
test runs in its own workload container. When a load-generator image is already
local, the installer probes whether a Docker socket can be bind-mounted and
selects `process` mode if the probe fails. On a first install, `./start.sh`
performs that probe immediately after pulling the image and falls back to
process mode if needed.

It writes `config.env` and generates JWT, file-encryption and credential-encryption secrets.
Image namespace, Compose project name, single-customer generator scope, and
disabled AI are safe installer defaults.
They remain editable in `config.env` after installation.
The configured timezone controls service logs and the
daily retention cleanup schedule (03:00 in that timezone). Dates in the web
interface are rendered in each viewer's browser timezone.

Full backups are written to `BACKUP_PATH`. Each archive includes `config.env`
alongside MongoDB, BreakTest DB and, on installations that still run them,
PostgreSQL and Grafana data so restore has the matching secrets. With
`TIMESCALEDB_ENABLED=false` the backup logs that it skips PostgreSQL and backs
up everything else. Otherwise a stopped TimescaleDB fails the backup: it may
still hold results that are not copied yet. Fresh generated configurations keep the two newest timestamped
archives with `LOCAL_BACKUP_RETENTION_COUNT=2`; an older `config.env` without
that key keeps all existing archives on its first run. For Hetzner Storage Box,
`BACKUP_INSTALLATION_NAME` is optional for backward compatibility: leaving it
empty preserves the old remote directory, while setting a unique name stores
new backups below that name.
Run a backup from the bundle directory with `./full_backup.sh`. Manual backups
should run in a durable shell or service session: interrupting the command
aborts the backup and terminates only the database dump sessions owned by that
run. `MAX_PARALLEL` controls concurrent PostgreSQL dumps, while
`BACKUP_DISK_HEADROOM_GB` adds free-space headroom to the preflight check.
The backup contains `config.env`, the backend's embedded store
(`backend_store.tar`) and the BreakTest DB results volume
(`breaktest_db_data.tar`), plus the TimescaleDB databases and Grafana while
TimescaleDB is enabled. With `TIMESCALEDB_ENABLED=false` they are skipped, even
when their data is still on disk. Restore the BreakTest DB results with
`./restore_breaktest_db.sh backups/full_backup_<timestamp>.tar` and the store
with `./restore_backend_store.sh` from the same archive; existing results are
never overwritten.

## Public URL and TLS

The externally visible origin and local TLS behavior are configured separately:

```env
BREAKTEST_PUBLIC_URL=https://office.example.com
BREAKTEST_TLS_MODE=letsencrypt
```

`BREAKTEST_PUBLIC_URL` is the canonical origin for application links, secure
cookies, and external load-generator connections. BreakTest automatically maps
`https` to `wss` and `http` to `ws`.

`BREAKTEST_TLS_MODE` accepts:

- `disabled`: Traefik serves HTTP on `HTTP_PORT`; the public URL must use `http`.
- `letsencrypt`: Traefik serves HTTPS and obtains a certificate; the public URL
  must use `https`, and ports `HTTP_PORT` and `HTTPS_PORT` must be reachable.
- `external`: an upstream proxy terminates HTTPS and forwards HTTP to
  `HTTP_PORT`; the public URL must use `https`, and this stack does not publish
  port 443.

Upgrades automatically migrate legacy `CONTROLLER_HOST`, `ENABLE_SSL`, and
`ENABLE_HTTPS` settings to the canonical variables and retain a timestamped
backup of `config.env`. Legacy Traefik values matching the generated defaults
are removed; customized `TRAEFIK_*` values are preserved and reported during
startup. Contradictory legacy SSL flags fail with a clear error instead of
silently selecting an insecure connection.

Then start:

```bash
./start.sh
```

## TimescaleDB configuration

This section only applies with `TIMESCALEDB_ENABLED=true`.
Set database tuning values in `config.env`, then run `./start.sh` to recreate
services whose Compose configuration changed. A plain container restart does
not apply a changed Compose command. Schedule this outside active tests because
recreating TimescaleDB interrupts database connections.

The self-host bundle now passes `POSTGRES_MAX_WAL_SIZE`, `POSTGRES_WAL_LEVEL`,
`POSTGRES_MAX_WAL_SENDERS`, `TIMESCALEDB_ENABLE_DIRECT_COMPRESS_COPY`,
`TIMESCALEDB_ENABLE_IN_MEMORY_RECOMPRESSION`, and
`TIMESCALEDB_ENABLE_DIRECT_COMPRESS_ON_CAGG_REFRESH` to PostgreSQL. Older bundles
ignored these keys even when they were present in `config.env`.

For compression parity with the original source deployment's sample configuration:

```env
TIMESCALEDB_ENABLE_DIRECT_COMPRESS_COPY=true
TIMESCALEDB_ENABLE_IN_MEMORY_RECOMPRESSION=true
TIMESCALEDB_ENABLE_DIRECT_COMPRESS_ON_CAGG_REFRESH=true
POSTGRES_MAX_WAL_SIZE=2GB
```

Direct COPY compression affects eligible new writes; it does not retroactively
compress all existing data. Direct COPY and aggregate-refresh compression now
default to enabled in both deployments, matching the source sample configuration.
Existing explicit `false` values remain effective; change them to `true` to
use compression. Set either flag to `false` to disable that feature.

WAL settings are independently configurable. Self-host defaults are
`POSTGRES_WAL_LEVEL=minimal` and `POSTGRES_MAX_WAL_SENDERS=0`, matching the
original source deployment. Use this pair only when replication and
point-in-time recovery are not required. Changing `wal_level` to `minimal`
requires `max_wal_senders=0` and affects backup/recovery capabilities.
With `minimal` and non-zero senders, PostgreSQL refuses to start. Both
`start.sh` and `upgrade.sh` reject this combination before recreating services.
Existing explicit values are preserved; set `replica` or `logical` explicitly
when replication/PITR is required. WAL is
still generated for ordinary writes to existing tables with `minimal`.
`POSTGRES_MAX_WAL_SIZE` now defaults explicitly to `1GB`; preserve an existing
custom or image-tuned value in `config.env` if needed.

Check effective settings in the affected customer database after recreation:

```sql
SHOW timescaledb.enable_direct_compress_copy;
SHOW timescaledb.enable_in_memory_recompression;
SHOW timescaledb.enable_direct_compress_on_cagg_refresh;
SHOW wal_level;
SHOW max_wal_senders;
SHOW max_wal_size;
```

Matching these six settings does not reproduce source-deployment performance
by itself. Fresh self-host and source samples still differ in worker processes
(64 vs 128), parallel workers (16 vs 24), TimescaleDB background workers (32 vs
96), and `work_mem` (64MB vs 128MB). These are intentional sizing differences;
compare effective settings on both servers and explicitly match the benchmark's
resource configuration, which may also differ from either sample.

Existing `config.env` files are not rewritten by this change. Previously ignored
values in them now take effect; inspect those values before applying the updated
bundle. Database/role overrides and persisted PostgreSQL configuration should
also be considered when comparing deployments.

## Images and Versions

The compose file pulls BreakTest runtime images from Docker Hub:

```text
breakingit/breaktest-backend:${BREAKTEST_BACKEND_VERSION}
breakingit/breaktest-frontend:${BREAKTEST_FRONTEND_VERSION}
breakingit/breaktest-ai-assistant:${BREAKTEST_AI_ASSISTANT_VERSION}
breakingit/breaktest-loadgenerator:${BREAKTEST_LOADGENERATOR_VERSION}
breakingit/breaktest-pg-proxy:${BREAKTEST_PG_PROXY_VERSION}
```

The bundle release version is pinned in `BREAKTEST_VERSION`. Each image also
has its own version in `version.env`, because unchanged images are reused from
the previous release instead of being rebuilt and republished. The release
pipeline writes these values; do not edit `version.env` by hand.

To temporarily run a different version (rollback, release candidate), set
`BREAKTEST_VERSION` in `config.env`; it takes precedence over all per-image
versions in `version.env`. Remove the override to follow bundle releases again.

### Docker runtime sources and licenses

BreakTest runtime images include GNU GPL and LGPL license texts, component
versions and source instructions under `/licenses/system/`. The matching
source image is available from the same registry at no additional charge.
Use the image label to find the exact source tag, even when services in one
release have different versions.

For a running local load generator, copy the sources without starting another
service. The source download includes Chromium and can exceed 2 GB.

```bash
container=$(docker compose --env-file version.env --env-file config.env --profile loadgenerator ps -q loadgenerator)
image=$(docker inspect --format '{{.Image}}' "$container")
source_tag=$(docker image inspect --format '{{index .Config.Labels "nl.breakingit.corresponding-source"}}' "$image")
platform=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image")
docker pull --platform "$platform" "$source_tag"
source_id=$(docker create --platform "$platform" "$source_tag")
docker cp "$source_id:/source" ./generator-source
docker rm "$source_id"
docker cp "$container:/licenses/system/SHA256SUMS" ./generator-source/runtime-checksums
(cd generator-source && sha256sum -c runtime-checksums)
```

The source archive includes Alpine build recipes, patches and BusyBox
configuration, Chromium sources and credits, and matching Debian sources
where applicable. See `notices/NOTICE.txt` for rebuild instructions and
library replacement rights. Mirror source images alongside runtimes for
offline installations. Older images without this label predate this
packaging. Identify them by digest and architecture when contacting
BreakTest support.

### Rust components and Inter fonts

The backend and load generator include unmodified Rust components licensed
under the Mozilla Public License 2.0, including dependencies of the bundled
`bt` CLI. Each image supplies their original source archives at no charge in
`/licenses/rust/`, alongside the license and upstream links in `NOTICE.txt`.
For example, to copy the backend sources from a running installation, run

```bash
docker compose --env-file version.env --env-file config.env \
  cp backend:/licenses/rust ./backend-rust-sources
```

Extract the `.crate` files with `tar -xzf`. The MPL governs these source files,
including your rights to modify and redistribute them.

The frontend serves the Inter font copyright notice and SIL Open Font
License 1.1 at `/licenses/Inter-OFL.txt` on your BreakTest site. The same
file is available inside the frontend image at `/licenses/fonts/Inter-OFL.txt`.

### JMeter WebSocket Samplers (LGPL-3.0-or-later)

Stock Apache JMeter in the load generator uses Peter Doornbosch’s JMeter
WebSocket Samplers 1.3.1 under the GNU Lesser General Public License,
version 3 or later. BreakTest JMeter uses its native WebSocket implementation.

The image includes the plugin source, build scripts, copyright notices and
both license texts. To copy them from a running local generator, run

```bash
docker compose --env-file version.env --env-file config.env --profile loadgenerator \
  cp loadgenerator:/licenses/jmeter-websocket-samplers ./websocket-plugin
```

See `NOTICE.txt` in that directory for instructions to rebuild and replace
the plugin, including when using separate workload containers.

### Modified k6 component (AGPL-3.0)

Breaking IT modified [Grafana k6](https://github.com/grafana/k6) for BreakTest
results storage, transactions and browser metrics. The bundled revision dates
from 2026-11-09 and is licensed under the GNU Affero General Public License v3.

[Download the complete k6 source](https://codeload.github.com/Breaking-IT/k6/tar.gz/6c2d1aa43564bacc6844fc6a9624243ab5949983)
or [browse the exact revision](https://github.com/Breaking-IT/k6/tree/6c2d1aa43564bacc6844fc6a9624243ab5949983)
at no charge.

The load generator image also contains the source archive, vendored dependencies,
build scripts, license and modification notice. To retrieve these files from
a running local generator, run

```bash
docker compose --env-file version.env --env-file config.env --profile loadgenerator \
  cp loadgenerator:/licenses/k6 ./k6-source
```

See `k6-source/NOTICE.txt` for offline build instructions. If running a
different generator version, use the source supplied with that image.

## Local Load Generator

The guided installer always starts a local load generator. Disable it later by
clearing `COMPOSE_PROFILES`:

```env
COMPOSE_PROFILES=loadgenerator
```

Leave `COMPOSE_PROFILES` empty if this controller should run without a local generator.

The local load generator can be scoped in `config.env`:

```env
LOAD_GENERATOR_RUN_MODE=container
# LOAD_GENERATOR_DOCKER_SOCKET=/var/run/docker.sock
# LOAD_GENERATOR_CPU_LIMIT=4.0
# LOAD_GENERATOR_MEMORY_LIMIT=4096m
LOAD_GENERATOR_PUBLIC=false
LOAD_GENERATOR_CUSTOMER_NAME=Default
```

`container` is preferred because every JMeter or K6 test runs in its own
workload container. When the image is available, the installer probes whether
a Docker socket can actually be bind-mounted (preferring
`/var/run/docker.sock` inside Docker Desktop or Colima VMs over the macOS
client path from `DOCKER_HOST` / `docker context inspect`). On a first install,
`./start.sh` performs the real probe after pulling the image. It also repeats
the check on later starts. If the socket is still unavailable after four attempts,
it warns and starts in process mode. Live and Test Summary identify this as
**Process (Docker fallback)**.
Set `LOAD_GENERATOR_DOCKER_SOCKET` only when the probe must use a specific
path. The optional CPU and memory limits cap the load generator; container-mode
test workloads inherit the same limits.

The guided installer always keeps the local generator private to the default
customer. Service-provider deployments can change these advanced settings in
`config.env` after installation.

## Grafana

The local Grafana reads TimescaleDB and is only available with
`TIMESCALEDB_ENABLED=true`. It is disabled by default. To enable it, set:

```env
GRAFANA_ENABLED=true
GRAFANA_ADMIN_PASSWORD=choose-a-strong-password
GRAFANA_IP_ALLOWLIST=127.0.0.1/32,::1/128,203.0.113.10/32
```

`./start.sh` adds the `grafana` Compose profile, serves Grafana at
`/grafana` on the public URL, provisions the BreakTest System Monitoring
dashboard and a Timescale datasource for `breaktest_monitoring`, and generates
credentials for the dedicated `graf_breaktest_monitoring_ro` database role.
Sign in as `admin` with `GRAFANA_ADMIN_PASSWORD`.
Traefik only accepts Grafana traffic from `GRAFANA_IP_ALLOWLIST`
(localhost only by default). Bare IPs are expanded to `/32` or `/128`.
Grafana state is stored in the `grafana_data` Docker volume.

When `BREAKTEST_TLS_MODE=external`, also configure the IP or network of the
upstream reverse proxy:

```env
TRAEFIK_TRUSTED_PROXY_IPS=10.0.0.10/32
```

The proxy must send `X-Forwarded-For` with the real client address. BreakTest
trusts that header only when the request comes from `TRAEFIK_TRUSTED_PROXY_IPS`;
the Grafana allowlist then checks the forwarded client address. Never set this
to an unrestricted range such as `0.0.0.0/0`.

## AI Assistant

The AI assistant is disabled by the guided installer. To select an inference
provider, authenticate, and choose a model, run this from the Selfhost bundle
directory:

```bash
./ai-setup.sh
```

Hermes presents its provider and model picker inside a one-off AI-assistant
container. For an OpenAI subscription, choose **OpenAI**, then **OpenAI Codex**;
Hermes prints an OpenAI device URL and one-time code for login. Provider
configuration and credentials are stored only in the project-scoped Hermes
Docker volume. `config.env` contains no OpenAI tokens, provider API keys, or AI
model selection. The command enables the `ai-assistant` Compose profile and
starts the stack. Re-run it to change provider/model or re-authenticate.

Backend access also requires a BreakTest license with the AI assistant entitlement enabled.

## Operations

Start:

```bash
./start.sh
```

Follow logs:

```bash
./start.sh -f
```

Start with locally built images instead of pulling from Docker Hub:

```bash
./start.sh --no-pull -f
```

`start.sh` checks for free disk space before Docker pulls or starts the stack,
waits for the database and backend health checks, and exits with service logs if
they do not become healthy. The default safety threshold is 2 GiB and can be
changed with `BREAKTEST_MIN_FREE_DISK_GB`. The startup health-check budget can
be increased for large installations with
`BREAKTEST_STARTUP_HEALTH_TIMEOUT_SECONDS` (default: 300 seconds). A
`./start.sh --restart <service>` operation skips the full-stack health wait.

Set a static Docker Compose project name in `config.env` to isolate containers and volumes:

```env
BREAKTEST_COMPOSE_PROJECT_NAME=breaktest-selfhost-test
```

Removing the self-host directory does not remove Docker named volumes. For a
deliberate, destructive fresh reset, stop the stack and remove its project
volumes explicitly (after taking any needed backups):

```bash
./stop.sh
docker compose --env-file version.env --env-file config.env \
  -f docker-compose.yaml -p "${BREAKTEST_COMPOSE_PROJECT_NAME:-breaktest}" down -v
```

With `TIMESCALEDB_ENABLED=true`, TimescaleDB uses the project-scoped Docker volume by default. To store its
database on a dedicated host disk, configure an absolute path in `config.env`:

```env
POSTGRES_DATA_PATH=/data/timescaledb
```

Both `start.sh` and `upgrade.sh` preserve this setting and validate/create the
directory before starting TimescaleDB. Stop the stack before changing this
setting on an existing installation; changing it selects a different
PostgreSQL data directory and does not copy data automatically.

Then start an isolated local test stack with its own Docker volumes:

```bash
./start.sh --no-pull -f
```

Stop that isolated test stack. Docker volumes are preserved:

```bash
./stop.sh
```

Restart one service:

```bash
./start.sh -r backend
```

Upgrade to the latest release (updates the bundle via `git pull`, then pulls
the images pinned by the new `version.env`, restarts services, and removes the
superseded images after the replacement stack starts successfully):

```bash
./upgrade.sh
```

The backend checks the public self-host `version.env` once per day for a newer
stable release. SuperAdmins receive one release notification, with upgrade steps,
under **Menu → Notifications**, including in single-tenant installations. The
hamburger badge refreshes every minute. Other users cannot see release alerts.
The check compares the installed bundle's `BREAKTEST_VERSION`, not individual
image versions (which may be reused between releases). It never upgrades automatically.
Deleting an alert does not cause the same release to be announced again.

Set `BREAKTEST_RELEASE_CHECK_ENABLED=false` in `config.env` and recreate the
backend container to disable outbound release checks, for example on offline
installations. Failed checks leave the platform running and retry on the next
daily check. Only public release metadata is fetched; no installation or customer
data is sent. The source checkout reports its latest Git release tag through
`start.sh`; if no stable installed version is available, the first observed
release becomes a baseline and only subsequent releases produce notifications.

Pull and restart at the currently pinned version without updating the bundle:

```bash
./upgrade.sh --no-bundle-update
```

Stop:

```bash
./stop.sh
```

## Self-host release notes

See [CHANGELOG.md](CHANGELOG.md) for self-host release notes. Release notifications
in self-host installations link to this document; source/development notifications
do not. Historical notes have not been backfilled.

Before publishing a self-host release, maintainers should replace the placeholder
under `Unreleased` with reviewed, user-facing changes, fixes, and any required
upgrade actions. Move those notes under a `## <version> - <date>` heading matching
`BREAKTEST_VERSION`, and start a fresh `Unreleased` section. Include changes in
application images shipped by the bundle, even when only some images change.
Both the release workflow and `scripts/release_selfhost.sh` copy this file into
the public self-host repository with the rest of the bundle.

## Production Notes

- In `letsencrypt` mode, DNS for the public URL hostname must point at the server and ports 80/443 must be reachable for Let's Encrypt HTTP-01 validation.
- Do not mount application source code into runtime containers.
- Keep `config.env` private.
- Back up Docker volumes and the `backups/` directory before upgrades.
- Support should be tied to official BreakTest images and a valid license.
# Licensing

Start BreakTest, sign in as the interactive SuperAdmin, and open **Platform → License**. Pair the installation with your breaktest.io account, approve its short code in `/portal`, create or select a license there, then refresh and activate it in BreakTest. Portal credentials and raw license keys are never stored in Selfhost.

Official Selfhost images contact `https://breaktest.io` at every backend start. If that check fails because of a connection problem or HTTP 5xx response, BreakTest may continue using its last signed license until 72 hours after the last successful license validation, including across restarts. A definitive license-server rejection (for example, an expired, revoked, or unavailable license) clears that grace immediately. The License page remains available while restricted or operating in grace.

### Release notes in update notifications

Stable releases publish a generated `CHANGELOG.md` and `releases.json` alongside
`version.env`, after the required image builds and tests succeed. The daily
SuperAdmin update notification includes the available notes for every release
newer than the installed version, including upgrade requirements. The notes are
read from the advertised release's immutable tag. Releases from before this
history was introduced may not have notes; missing coverage is labelled.
The check never installs updates automatically.


### BreakTest DB

The release pipeline publishes `breakingit/breaktest-db` for Linux amd64 and
arm64 alongside the other images. `version.env` pins `BREAKTEST_DB_VERSION`;
the standard global `BREAKTEST_VERSION` override also applies to this image.
The `results-migration` service of an installation with TimescaleDB uses
`breakingit/breaktest-db-migration` at the same version; an installation that
loads images by hand needs it only while TimescaleDB is enabled.
Use a bundle released with BreakTest DB support; older releases do not have this image.

BreakTest DB is required on every self-host installation. `./start.sh` and
`./upgrade.sh` set `BREAKTEST_DB_ENABLED=true` in `config.env`, also when it was
`false`, and remove the former `BREAKTEST_DB_APPLICATION_PREVIEW` flag. Keep the
existing admin token. No volume or customer setting needs to change.

The scripts add the `breaktest-db` profile before pulling images and
generate/persist an admin token if missing. The backend and the local load generator use the internal service
URL; remote load generators automatically write through `BREAKTEST_PUBLIC_URL` and
Traefik. Synthetic monitoring writes (`/ingest/batch` and `/upsert/*` with a
`Bearer smdb.` credential) are also routed to BreakTest DB by Traefik, so they do
not need pg-proxy. Set `BREAKTEST_DB_INGEST_URL` only
to send every generator to another origin. Only producer POST routes are exposed;
administration/query endpoints remain inside the Docker network.

One ordered ingestion lane per generator is used by default to avoid multiplying
watermark traffic for distributed fleets. Extra lanes can help individual
generators with upload throughput constraints; benchmark before increasing them.
`BREAKTEST_DB_LANES` is an optional tuning override (1–4), not a required setting.

The `breaktest_results` named volume stores portable results; the backend mounts it
read-only for results/backup and separately for restore. Do not remove this volume
when stopping/upgrading. The ordinary load-generator image now includes the BreakTest DB
k6 writer and the BreakTest/JMeter-fork listener, alongside TimescaleDB support.
After upgrading existing generators, choose the customer storage setting in the UI.

On installations that still run TimescaleDB, the backend copies the existing
TimescaleDB data to BreakTest DB in the background.

## Native Rust backend

The `backend` service runs the complete Rust backend by default. No backend-selection
flags or native-control overlay are required. Run `./start.sh` or `./upgrade.sh`;
existing data volumes and the service name remain unchanged. The backend image is
`breaktest-backend`, with its version pinned through `BREAKTEST_BACKEND_VERSION`.
Releases up to v26.11.1 published the Python backend under that name and the Rust
backend as `breaktest-backend-api-rs`; the bundle's compose file and `version.env`
always refer to the right one. The backend applies schema migrations itself
when it starts. A migration failure leaves the backend stopped; fix the failure and
rerun startup. Back up existing data before upgrading.

**Upgrading from a release older than v26.10.3** is a stop-over upgrade: first
upgrade to **v26.11.1** (it applies the historical database migrations), then to
this version. The backend refuses to start on an older database and says so.

`BACKEND_NATIVE_UID`/`BACKEND_NATIVE_GID` default to the previous Python container's root
identity to retain access to existing backup/results files without changing their ownership.
You can configure a non-root identity after granting it access to those shared directories.
Historical repair scripts remain offline utilities.

## Copy existing customer results to BreakTest DB

Use `./migrate_customer.sh plan --customer CUSTOMER_ID`, followed by
`./migrate_customer.sh copy --customer CUSTOMER_ID --test TEST_ID` to validate one
completed test before copying the customer. The wrapper uses the running deployment's
configuration and storage volume. It leaves TimescaleDB intact and enables verified
copies through the customer's Results storage setting.
See [migration requirements, commands and rollback](migration/README.md).

### Store BreakTest DB on a separate disk

By default results use the existing `breaktest_results` Docker volume. To use a
host directory, prepare an absolute path owned by the storage UID/GID and set:

```sh
sudo install -d -o 1000 -g 1000 -m 750 /data/breaktest-db
```

```dotenv
BREAKTEST_DB_DATA_PATH=/data/breaktest-db
```

The directory overrides the named volume for the store, backend read/restore mounts,
full backup and restore scripts. The migration wrapper follows the running store's
mount and checks it against the backend configuration. Leave the setting blank to
keep named-volume behavior, including `BREAKTEST_DB_VOLUME_NAME`.

**For an existing installation, do not simply change the setting and start.** Wait
for tests to finish and stop the backend and BreakTest DB so ingestion, finalization,
retention and deletion cannot change files. Copy the entire old results volume to
the new directory, preserving ownership and permissions. Verify file counts and
checksums before setting the path and recreating both services with `start.sh`.
Check health and historical results before allowing tests again. Keep the old volume
for rollback; remove it only after you no longer need that copy. Rollback after new
writes requires reconciling those writes, not just clearing the path setting.

Startup and backup/restore reject missing or relative configured paths. They do not
silently select a different empty directory. On Linux the storage process runs as
UID/GID 1000 and needs write permission on the destination. The path is on the
Docker host, not inside the container. Backups keep the same archive layout whether
results use a named volume or a host directory.
