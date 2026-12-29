# BreakTest Self-Hosted Runtime

This repository contains the public deployment bundle for running BreakTest from prepared Docker images. It does not contain application source code.

## Quick start

For a new installation, [check the requirements](#requirements), then run these
commands from the bundle directory. No license is required.

```bash
./install.sh
./start.sh
```

1. In the [installer](#install), choose the network settings, public URL and
   timezone. For a local trial, keep the defaults if port 80 is available.
2. When the services are healthy, open the URL printed by `./start.sh`.
   Sign in with username `admin` and temporary password `admin`. Choose a
   new password when prompted.
3. Select **Create Demo Project**, then **Launch Test**. The local generator
   runs BenchMart for five minutes and peaks at 250 virtual users. The
   summary opens automatically. You can reopen it from **Results**.

> **Note:** This repository is a generated release artifact. Its content is
> maintained in the BreakTest source repository (`deploy/selfhost/`) and
> published here by the release pipeline, one commit per release. Direct
> commits or pull requests against this repository will be overwritten by the
> next release — please report issues to BreakTest support instead.

## Upgrade external load generators

Pause synthetic monitors before upgrading the controller. Upgrade remote and
external generators to the matching release, reconnect them with synthetic
monitoring enabled, then resume monitors. The controller checks for
both `breaktest-db-sm-v1` and `vu-budget-v1` before dispatch. Older generators, including v26.12.7,
cannot read the new monitoring payload. The scenario editor marks them as
requiring an upgrade and the backend logs a dispatch error.

## One-time maintenance

Fresh installations can skip the [scripts directory](scripts/). The bundle
includes these tools so older installations have the matching versions.
Run these commands from the installation directory only when needed.

| When to use it | Command |
| --- | --- |
| Move an existing MongoDB installation to the embedded store | `./scripts/migrate-to-sqlite.sh --help` |
| Preview compaction of saved runs from before BreakTest DB 0.3.0 | `./scripts/compact-results.sh` |

## Move from MongoDB to the embedded store

Run `./upgrade.sh` from the installation directory. Use the same
`--project-name` as before. Take a full backup first and finish active tests.
For unattended upgrades, `--yes` confirms the restarts and migration.

1. If MongoDB and TimescaleDB are still in use, the launcher checks the
   results copy. If the copier is missing and the copy is incomplete, it
   starts the last MongoDB release (v26.12.3) using the existing volumes.
   The launcher uses the pinned public bundle commit from local Git history
   or fetches it from GitHub. Install Git and tar and remove any
   `BREAKTEST_VERSION` override first. If GitHub is unreachable, make sure
   `git cat-file -e 8b2c042b280cac763b3bf0e7170710e5737e5467^{commit}` succeeds
   in the installation checkout before starting. The release images must
   also be available to Docker.
2. While the copy is pending, the command exits nonzero and leaves the
   intermediate release running. Check **Customers** and the results-migration
   logs. Resolve skipped tests, empty sources and customers switched back to
   TimescaleDB before continuing. If verification reports an invalid customer
   ID, check the named mapping or test against its original customer and
   verified migration record. Both must reference the same customer using
   lowercase hexadecimal strings. Do not delete records to bypass verification.
   Run `./upgrade.sh` again when ready.
3. Once results are ready, or on MongoDB installations without TimescaleDB,
   `upgrade.sh` runs `migrate-to-sqlite.sh`. It checks free space, stops the
   application, backs up MongoDB under `BACKUP_PATH`, copies metadata and files
   to SQLite in `backend_data`, and starts the current release. It sets
   `BREAKTEST_STORE=sqlite` and disables the old TimescaleDB stack.
   Future upgrades skip these migration steps.

If a step fails before the switch, MongoDB is unchanged and the script prints
how to start the previous release again. The MongoDB volume is kept; the
script prints the command to delete it once you are satisfied.

## Requirements

- Docker Engine
- Docker Compose v2, or `docker-compose`
- `openssl`
- Optional network access to `https://breaktest.io` for license pairing and validation

## Services and storage

A new installation runs Traefik, the frontend, the backend, BreakTest
DB and the local load generator. Test results and synthetic monitoring are
stored in BreakTest DB, which is always enabled (`BREAKTEST_DB_ENABLED=true`).

The upgrade bridge uses its pinned migration image.
`BREAKTEST_DB_SOURCE_VERSION` in version.env identifies the upstream release tag for
the current server. No source checkout is needed. Keep the existing results
volume and admin token on upgrade. The source change itself requires no
conversion of BreakTest DB results.

The embedded SQLite store and encrypted files live in the backend data
volume. Only the upgrade process starts legacy database services. It leaves
the source volumes and any existing host data directories in place.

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

## Full backups

Run `./full_backup.sh` from the bundle directory in a durable session. The
host needs Python 3 and a seekable filesystem at `BACKUP_PATH`. The script
streams each component directly into one private `.tar.partial` file and
publishes the timestamped tar and latest link after validation.

Each archive contains `config.env` (including secrets), the embedded SQLite
store, files and saved AI and MCP settings (`backend_store.tar`), and BreakTest DB results
(`breaktest_db_data.tar`).

Plan for one new archive alongside retained backups and any temporary space
used by the database snapshot. The script checks available space against the
estimated results size plus `BACKUP_DISK_HEADROOM_GB` before and after writing
metadata. Fresh installations keep the two newest archives with
`LOCAL_BACKUP_RETENTION_COUNT=2`. Omitting the setting disables pruning.

If you previously enabled Hetzner uploads, schedule off-site transfers separately
before upgrading. Remove the old storage settings and revoke the host's storage
access once the replacement is verified.

Restore results with `./restore_breaktest_db.sh backups/full_backup_<timestamp>.tar`
and the embedded store with `./restore_backend_store.sh` from the same archive.
Existing results are never overwritten.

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

## Images and Versions

The compose file pulls BreakTest runtime images from Docker Hub:

```text
breakingit/breaktest-backend:${BREAKTEST_BACKEND_VERSION}
breakingit/breaktest-frontend:${BREAKTEST_FRONTEND_VERSION}
breakingit/breaktest-loadgenerator:${BREAKTEST_LOADGENERATOR_VERSION}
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

## AI Assistant

Sign in as a SuperAdmin and open **Platform → AI Configuration**. Choose a provider, enter its key, select a model and click **Test and save**. The connection applies to chat and automated analysis across the installation. Keep `CREDENTIAL_ENCRYPTION_KEY` stable. Built-in access includes AI. Paid license entitlements and account and customer permissions still apply. Existing Hermes logins are not imported. For custom endpoints, set `AI_ALLOWED_BASE_URLS` to a comma-separated list of exact base URLs in `config.env` before starting the backend.

To connect your own AI client, open **Platform → AI Configuration → MCP** as a SuperAdmin. Enable MCP and copy the Streamable HTTP server URL. You can also preconfigure the public HTTPS origin using `MCP_PUBLIC_ORIGIN`. OAuth grants access to one project. Results are read-only by default. You can also authorize script access, workload edits and test execution within your role. For personal token access, open **API Tokens → Add New Token → Personal · API and MCP** and supply the token as a bearer credential. Editors and admins can change scripts and scenarios and run tests without confirmation. Delete the token on the same page to revoke it. MCP works even when integrated chat is off.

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

### Compact older saved runs

BreakTest DB 0.3.0 already compacts new runs when they finish. To list existing
sealed runs and legacy lock files without modifying storage, run
`./scripts/compact-results.sh` on the Docker host. For a custom Compose project, pass
`--container NAME` with its DB container name. The default is
`breaktest-breaktest-db-1`.

Schedule downtime. Finish active tests, suspend scheduled work and stop external
writers. Keep other readers, backups and migrations off this storage throughout.
Use the same installation directory and Docker context as the running stack.
Stop the containers without removing them so the script can reuse the DB image
and /data mount.

```bash
./stop.sh
./scripts/compact-results.sh --apply
./start.sh --no-pull
```

Check each command before continuing. The script never starts services. If it
exits with an error, inspect the output before restarting. It returns nonzero
for failed runs, even if other runs succeeded. Rerunning checks all runs again
and leaves already compact runs unchanged.

Online backups omit monitoring sweep locks. If a restored monitoring catalog
is missing its empty `.sweep.lock`, the dry run reports it and `--apply`
creates it as UID/GID 1000 so the offline backup can open it. These files
remain in place if backup fails. Existing sweep locks are never overwritten.

Before repairing run locks or compacting runs, the script creates a private, uncompressed
offline DB archive under `./backups` and checks its tar listing. Use
`--backup-dir /path/on/another/disk` for a different location outside the DB
mount. Allow room for the archive, a new checkpoint manifest and a full read
of every run. Storage must support hard links and atomic directory exchange.
The archive covers BreakTest DB only. Keep your regular full installation
backups too.

For sealed runs, the script repairs empty, single-link root-owned publication
locks and the shared maintenance lock when needed. It runs the native compact
command as UID/GID 1000, one run at a time. Savings refer to checkpoint bytes.
Keep the backup until you have checked historical charts, totals and coverage.

### Storage and reset

Removing the self-host directory does not remove Docker named volumes. For a
deliberate, destructive fresh reset, stop the stack and remove its project
volumes explicitly (after taking any needed backups):

```bash
./stop.sh
docker compose --env-file version.env --env-file config.env \
  -f docker-compose.yaml -p "${BREAKTEST_COMPOSE_PROJECT_NAME:-breaktest}" down -v
```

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

## Licensing

No license is required for setup or testing. Built-in access allows 1,000
concurrent virtual users across all runs, one performance test at a time,
three generators per test including cloud generators, and three platform
accounts including the administrator. Synthetic monitoring allows six starts
per script in a rolling hour and two concurrent runs. Service-provider mode
requires a license.

To activate a license, sign in as the interactive SuperAdmin, and open **Platform → License**. Pair the installation with your breaktest.io account, approve its short code in `/portal`, create or select a license there, then refresh and activate it in BreakTest. Portal credentials and raw license keys are never stored in Selfhost.

Paired installations contact `https://breaktest.io` at every backend start. If that check fails because of a connection problem or HTTP 5xx response, BreakTest may continue using its last signed license until 72 hours after the last successful license validation, including across restarts. A definitive license-server rejection (for example, an expired, revoked, or unavailable license) clears that grace immediately. When signed access ends, built-in limits apply again.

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

BreakTest DB is required on every self-host installation. `./start.sh` and
`./upgrade.sh` set `BREAKTEST_DB_ENABLED=true` in `config.env`, also when it was
`false`, and remove the former `BREAKTEST_DB_APPLICATION_PREVIEW` flag. Keep the
existing admin token. No volume or customer setting needs to change.

The scripts add the `breaktest-db` profile before pulling images and
generate/persist an admin token if missing. The backend and the local load generator use the internal service
URL; remote load generators automatically write through `BREAKTEST_PUBLIC_URL` and
Traefik. Synthetic monitoring writes (`/ingest/batch` and `/upsert/*` with a
`Bearer smdb.` credential) also go directly to BreakTest DB. Set `BREAKTEST_DB_INGEST_URL` only
to send every generator to another origin. Only producer POST routes are exposed;
administration/query endpoints remain inside the Docker network.

With `BREAKTEST_DB_LANES=auto` (the default), a managed Rust run reserves
four source tokens per generator when every selected generator advertises the
adaptive writer. Each CLI selects the active width from CPU availability and
queued bytes. Other runs reserve one source per generator. Set
`BREAKTEST_DB_LANES` to 1–4 to override the reservation. A smaller reservation
limits the writer and reduces watermark traffic.

The `breaktest_results` named volume stores portable results; the backend mounts it
read-only for results/backup and separately for restore. Do not remove this volume
when stopping/upgrading. The ordinary load-generator image now includes the BreakTest DB
k6 writer and the BreakTest/JMeter-fork listener.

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
