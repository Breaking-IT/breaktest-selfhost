#!/bin/bash

set -Eeuo pipefail

# Backups contain config.env and therefore installation secrets. Keep all
# staging files, logs, and published archives private regardless of the
# invoking user's default umask.
umask 077

if [[ -f config.env ]]; then
    # shellcheck disable=SC1091
    source config.env
fi

BACKUP_PATH=${BACKUP_PATH:-./backups}
BACKEND_CONTAINER=${BACKEND_CONTAINER:-backend}
# Keep all existing local backups when upgrading from a config.env that did
# not have this setting. Fresh generated/sample configs set an explicit
# retention count.
LOCAL_BACKUP_RETENTION_COUNT=${LOCAL_BACKUP_RETENTION_COUNT:-0}
BACKUP_DISK_HEADROOM_GB=${BACKUP_DISK_HEADROOM_GB:-5}

if ! [[ $LOCAL_BACKUP_RETENTION_COUNT =~ ^[0-9]+$ ]]; then
    printf '%s\n' 'ERROR: LOCAL_BACKUP_RETENTION_COUNT must be a non-negative integer' >&2
    exit 1
fi

if ! [[ $BACKUP_DISK_HEADROOM_GB =~ ^[0-9]+$ ]]; then
    printf '%s\n' 'ERROR: BACKUP_DISK_HEADROOM_GB must be a non-negative integer' >&2
    exit 1
fi

mkdir -p "$BACKUP_PATH"
BACKUP_PATH=$(cd "$BACKUP_PATH" && pwd -P)
LOG_FILE="$BACKUP_PATH/backup.log"
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" | tee -a "$LOG_FILE"
}

die() {
    printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "ERROR: $*" | tee -a "$LOG_FILE" >&2
    exit 1
}

resolve_compose_container() {
    local service=$1
    local container_id

    container_id=$("${DOCKER_COMPOSE[@]}" "${COMPOSE_ARGS[@]}" ps -q "$service" 2>/dev/null | head -n 1)
    [[ -n $container_id ]] || die "Could not find running Compose service: $service"
    printf '%s' "$container_id"
}

[[ -f config.env ]] || die 'config.env is missing'
[[ -s config.env ]] || die 'config.env is empty'
[[ ${BREAKTEST_STORE:-} == sqlite ]] || die 'Run ./upgrade.sh to migrate the embedded store before backing up this release.'

if [[ -n ${BREAKTEST_COMPOSE_PROJECT_NAME:-} ]]; then
    if docker compose version >/dev/null 2>&1; then
        DOCKER_COMPOSE=(docker compose)
    elif docker-compose version >/dev/null 2>&1; then
        DOCKER_COMPOSE=(docker-compose)
    else
        die "Neither 'docker compose' nor 'docker-compose' is available"
    fi
    COMPOSE_ARGS=(-p "$BREAKTEST_COMPOSE_PROJECT_NAME")
    [[ ! -f version.env ]] || COMPOSE_ARGS+=(--env-file version.env)
    [[ ! -f config.env ]] || COMPOSE_ARGS+=(--env-file config.env)
    BACKEND_CONTAINER=$(resolve_compose_container "$BACKEND_CONTAINER")
else
    DOCKER_COMPOSE=()
    COMPOSE_ARGS=()
fi

TIMESTAMP=${BACKUP_TIMESTAMP:-$(date +%Y%m%d_%H%M%S)}
[[ $TIMESTAMP =~ ^[0-9]{8}_[0-9]{6}$ ]] \
    || die 'BACKUP_TIMESTAMP must use YYYYMMDD_HHMMSS format'
BACKUP_BASENAME="full_backup_${TIMESTAMP}"
PARTIAL_TARBALL="$BACKUP_PATH/${BACKUP_BASENAME}.tar.partial"
FINAL_TARBALL="$BACKUP_PATH/${BACKUP_BASENAME}.tar"
LATEST_LINK="$BACKUP_PATH/full_backup_latest.tar"
LATEST_TEMP="$BACKUP_PATH/.full_backup_latest.tar.$$"
LOCK_FILE="$BACKUP_PATH/.full_backup.lock"
LOCK_DIR="$BACKUP_PATH/.full_backup.lock.d"
LOCK_MODE=
PARTIAL_CREATED=0

handle_interrupt() {
    trap - HUP INT TERM
    log "Backup interrupted by $1"
    exit 130
}

cleanup() {
    local exit_code=$?
    if (( PARTIAL_CREATED )); then
        rm -f "$PARTIAL_TARBALL" "$LATEST_TEMP"
    fi
    if [[ $LOCK_MODE == mkdir ]]; then
        [[ ! -d $LOCK_DIR ]] || rmdir "$LOCK_DIR" 2>/dev/null || true
    fi

    return "$exit_code"
}

acquire_lock() {
    if command -v flock >/dev/null 2>&1; then
        exec 9>"$LOCK_FILE"
        if ! flock -n 9; then
            printf '%s\n' 'Another backup is already running' >&2
            exit 1
        fi
        LOCK_MODE=flock
    else
        # macOS does not ship flock; mkdir provides the same atomic fallback.
        if ! mkdir "$LOCK_DIR" 2>/dev/null; then
            printf '%s\n' 'Another backup is already running' >&2
            exit 1
        fi
        LOCK_MODE=mkdir
    fi
}

acquire_lock
trap cleanup EXIT
trap 'handle_interrupt HUP' HUP
trap 'handle_interrupt INT' INT
trap 'handle_interrupt TERM' TERM

# Only remove timestamp-shaped partial archives older than 48 hours.
find "$BACKUP_PATH" -maxdepth 1 -type f \
    -name 'full_backup_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9].tar.partial' \
    -mmin +2880 -delete

log "Starting full backup: $TIMESTAMP"
command -v python3 >/dev/null || die 'Python 3 is required to stream the backup archive'

# Docker cannot tell us a stream's length up front. Reserve one tar header,
# copy directly into the unpublished archive, then seek back to fill it in.
# GNU tar headers keep the same length even for members larger than 8 GiB.
append_stream() {
    python3 - "$PARTIAL_TARBALL" "$BACKUP_BASENAME/$1" 3<&0 <<'PYSTREAM'
import os
import shutil
import sys
import tarfile
import time

path, name = sys.argv[1:]
with open(path, 'r+b') as out, os.fdopen(3, 'rb') as source:
    start = out.seek(0, os.SEEK_END)
    out.write(bytes(512))
    shutil.copyfileobj(source, out, length=1024 * 1024)
    member = tarfile.TarInfo(name)
    member.size = out.tell() - start - 512
    if not member.size:
        sys.exit(f'Empty backup stream: {name}')
    member.mode = 0o600
    member.mtime = int(time.time())
    out.write(bytes(-member.size % 512))
    if name.endswith('/breaktest_db_data.tar'):
        if member.size < 1024 or member.size % 512:
            sys.exit('Incomplete results tar stream')
        out.seek(-1024, os.SEEK_END)
        if out.read(1024) != bytes(1024):
            sys.exit('Missing results tar end marker')
        out.write(bytes(1024))  # End of the outer archive.
    out.seek(start)
    out.write(member.tobuf(format=tarfile.GNU_FORMAT))
PYSTREAM
}

# The archive is written by the BreakTest DB image on this host, so an
# installation without registry access needs no further image.
breaktest_db_backup_image() {
    local container image
    if [[ -n ${BREAKTEST_DB_BACKUP_IMAGE:-} ]]; then
        printf '%s' "$BREAKTEST_DB_BACKUP_IMAGE"
        return 0
    fi
    if [[ ${#DOCKER_COMPOSE[@]} -gt 0 ]]; then
        container=$("${DOCKER_COMPOSE[@]}" "${COMPOSE_ARGS[@]}" ps -a -q breaktest-db 2>/dev/null | head -n 1)
    else
        container=${BREAKTEST_CONTAINER_PREFIX:-}breaktest-db
    fi
    image=''
    [[ -z $container ]] || image=$(docker inspect --format '{{.Image}}' "$container" 2>/dev/null) || image=''
    printf '%s' "${image:-python:3.13-slim}"
}

# Sealed BreakTest DB bundles are immutable; a live run is copied from its last
# checkpoint files and reopens with the store's normal restart recovery.
backup_breaktest_db() {
    local volume_name=$1 image
    # Bundles are already zstd-compressed; do not compress them again.
    image=$(breaktest_db_backup_image)
    if docker run --rm --log-driver=none --entrypoint breaktest-db "$image" --help 2>/dev/null | grep -q 'backup ROOT'; then
        docker run --rm --log-driver=none -v "$volume_name":/source:ro --entrypoint breaktest-db \
            "$image" backup /source
        return
    fi
    # A store image from before the backup command, or the public Python image
    # used when no store container exists, writes the same archive with Python.
    docker run --rm -i --log-driver=none -v "$volume_name":/source:ro --entrypoint python3 \
        "$image" - <<'PYBACKUP'
import fcntl, io, json, sys, tarfile
from pathlib import Path
root = Path('/source')
with tarfile.open(fileobj=sys.stdout.buffer, mode='w|') as archive:
    for top in root.iterdir():
        # Host metrics are telemetry whose segments are merged while the store runs.
        # The results copy's private work files are temporary and change while it runs.
        if top.name not in ('.monitoring', '.host-metrics', '.results-migration') and not top.name.startswith(('.incoming-', '.deleted-')):
            archive.add(top, './'+top.name)
    for t in (root/'.monitoring').glob('*'):
        prefix = './.monitoring/'+t.name+'/'
        if (t/'native.json').is_file():
            # Pin immutable extents while writers may publish newer catalogs.
            with (t/'.sweep.lock').open('rb') as lock:
                fcntl.flock(lock, fcntl.LOCK_SH)
                data = (t/'native.json').read_bytes()
                catalog = json.loads(data)
                if catalog['version'] != 2 or catalog['customer_id'] != t.name:
                    raise ValueError('invalid monitoring catalog')
                marker = tarfile.TarInfo(prefix+'native.json')
                marker.size = len(data)
                archive.addfile(marker, io.BytesIO(data))
                ids = {k for periods in catalog['parts'].values() for parts in periods.values() for k in parts}
                for k in sorted(ids):
                    if len(k)!=32 or any(c not in '0123456789abcdef' for c in k):
                        raise ValueError('invalid monitoring segment')
                    archive.add(t/'segments'/k, prefix+'segments/'+k)
PYBACKUP
}

breaktest_db_volume_bytes() {
    local volume_name=$1 kib
    # Size what the archive holds: host metrics are not part of it, so they are
    # not walked. A walk that fails must fail the preflight instead of yielding
    # a partial size.
    kib=$(docker run --rm --log-driver=none -v "$volume_name":/source:ro alpine:latest sh -c '
        set -e
        size=0
        for entry in /source/* /source/.[!.]* /source/..?*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            [ "$entry" = /source/.host-metrics ] && continue
            [ "$entry" = /source/.results-migration ] && continue
            walked=$(du -sk "$entry")
            size=$(( size + ${walked%%[!0-9]*} ))
        done
        echo "$size"' 2>/dev/null) || return 1
    [[ $kib =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$((kib * 1024))"
}

preflight_disk_space() {
    local size_bytes=$1 available_kb available_bytes required_bytes
    local gib=$((1024 * 1024 * 1024))

    available_kb=$(df -Pk "$BACKUP_PATH" | awk 'NR == 2 { print $4 }') \
        || die 'failed to determine available backup disk space'
    [[ $available_kb =~ ^[0-9]+$ ]] \
        || die 'invalid available disk space reported for backup path'
    available_bytes=$((available_kb * 1024))
    required_bytes=$((size_bytes + BACKUP_DISK_HEADROOM_GB * gib))

    log "Disk preflight: $(((available_bytes + gib - 1) / gib)) GiB available; $(((required_bytes + gib - 1) / gib)) GiB required (${BACKUP_DISK_HEADROOM_GB} GiB headroom)"
    (( available_bytes >= required_bytes )) \
        || die 'insufficient free disk space for full backup'
}

# Seek over payloads when checking the layout. No extraction or second copy.
verify_archive() {
    python3 - "$PARTIAL_TARBALL" "$BACKUP_BASENAME" <<'PYVERIFY'
import sys
import tarfile

path, prefix = sys.argv[1:]
with tarfile.open(path, 'r:') as archive:
    expected = [prefix + '/' + name for name in ('config.env', 'backend_store.tar', 'breaktest_db_data.tar')]
    if archive.getnames() != expected:
        sys.exit('Unexpected backup archive members')
    # Check the first results header without walking every run.
    with tarfile.open(fileobj=archive.extractfile(expected[2]), mode='r:'):
        pass
    with tarfile.open(fileobj=archive.extractfile(expected[1]), mode='r:') as store:
        if not any(m.isfile() and m.name.split('/')[-1] == 'breaktest.sqlite' for m in store):
            sys.exit('Embedded store backup holds no database')
PYVERIFY
}

run_retention() {
    local current_target=''
    local candidate base kept=0
    local -a candidates=()
    local sorted_candidates=''

    if (( LOCAL_BACKUP_RETENTION_COUNT == 0 )); then
        log 'Local backup retention is disabled; keeping all timestamped backups.'
        return 0
    fi

    if [[ -L $LATEST_LINK ]]; then
        current_target=$(readlink "$LATEST_LINK")
    fi

    for candidate in "$BACKUP_PATH"/full_backup_*.tar; do
        [[ -f $candidate && ! -L $candidate ]] || continue
        base=$(basename "$candidate")
        [[ $base =~ ^full_backup_[0-9]{8}_[0-9]{6}\.tar$ ]] || continue
        candidates+=("$base")
    done

    if ((${#candidates[@]} > 0)); then
        sorted_candidates=$(printf '%s\n' "${candidates[@]}" | sort -r)
    fi

    while IFS= read -r base || [[ -n $base ]]; do
        [[ -n $base ]] || continue
        if (( kept < LOCAL_BACKUP_RETENTION_COUNT )); then
            kept=$((kept + 1))
            continue
        fi
        [[ $base != "$current_target" ]] || continue
        log "Removing old local backup: $base"
        rm -f "$BACKUP_PATH/$base" || die "failed to remove old backup: $base"
    done <<<"$sorted_candidates"
}

# The project start.sh runs: the bundle sets BREAKTEST_COMPOSE_PROJECT_NAME,
# a source checkout COMPOSE_PROJECT_NAME; both default to breaktest.
COMPOSE_PROJECT_NAME=${BREAKTEST_COMPOSE_PROJECT_NAME:-${COMPOSE_PROJECT_NAME:-breaktest}}
BREAKTEST_DB_VOLUME="${BREAKTEST_DB_VOLUME_NAME:-${COMPOSE_PROJECT_NAME}_breaktest_results}"
if [[ -n ${BREAKTEST_DB_DATA_PATH:-} ]]; then
    [[ $BREAKTEST_DB_DATA_PATH == /* && $BREAKTEST_DB_DATA_PATH != / && $BREAKTEST_DB_DATA_PATH != *:* && -d $BREAKTEST_DB_DATA_PATH ]] \
        || die 'BREAKTEST_DB_DATA_PATH must be an existing absolute dedicated directory'
    BREAKTEST_DB_VOLUME=$BREAKTEST_DB_DATA_PATH
else
    docker volume inspect "$BREAKTEST_DB_VOLUME" >/dev/null 2>&1 \
        || die "BreakTest DB volume not found: $BREAKTEST_DB_VOLUME"
fi
results_bytes=$(breaktest_db_volume_bytes "$BREAKTEST_DB_VOLUME") \
    || die 'failed to determine BreakTest DB volume size'
preflight_disk_space "$results_bytes"
(set -C; : >"$PARTIAL_TARBALL") || die 'cannot create partial backup archive'
PARTIAL_CREATED=1
log 'Backing up config.env'
append_stream config.env <config.env || die 'config.env backup failed'
log 'Backing up the embedded metadata and file store'
docker exec "$BACKEND_CONTAINER" /breaktest-backend-api store backup - | append_stream backend_store.tar \
    || die 'embedded store backup failed'

# The metadata is already on disk, so available space now accounts for it.
preflight_disk_space "$results_bytes"
log 'Backing up BreakTest DB results'
backup_breaktest_db "$BREAKTEST_DB_VOLUME" | append_stream breaktest_db_data.tar \
    || die 'BreakTest DB backup failed'
verify_archive || die 'partial tar archive is corrupt'

mv -f "$PARTIAL_TARBALL" "$FINAL_TARBALL" \
    || die 'failed to publish timestamped backup archive'
chmod 600 "$FINAL_TARBALL" \
    || die 'failed to secure timestamped backup archive permissions'

ln -s "$(basename "$FINAL_TARBALL")" "$LATEST_TEMP" \
    || die 'failed to create temporary latest symlink'
if ! mv -Tf "$LATEST_TEMP" "$LATEST_LINK" >/dev/null 2>&1; then
    # BSD mv has no -T; its -f rename is still atomic for this exact target.
    mv -f "$LATEST_TEMP" "$LATEST_LINK" \
        || die 'failed to atomically update latest symlink'
fi

run_retention
PARTIAL_CREATED=0
log "Backup completed successfully: $FINAL_TARBALL"
