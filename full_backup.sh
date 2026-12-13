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
MONGO_USER=${MONGO_INITDB_ROOT_USERNAME:-admin}
MONGO_PASS=${MONGO_INITDB_ROOT_PASSWORD:-}
MONGO_DB=${MONGO_DATABASE:-breakingit}
POSTGRES_USER=${POSTGRES_USER:-admin}
POSTGRES_PASS=${POSTGRES_PASSWORD:-}
POSTGRES_HOST=${POSTGRES_HOST:-timescaledb}
POSTGRES_PORT=${POSTGRES_PORT:-5432}
POSTGRES_CONTAINER=${POSTGRES_CONTAINER:-timescaledb}
MONGO_CONTAINER=${MONGO_CONTAINER:-mongodb}
BACKEND_CONTAINER=${BACKEND_CONTAINER:-backend}
# With BREAKTEST_STORE=sqlite the backend's embedded store holds metadata and
# files; MongoDB then only holds the copy from before the move, so it is not
# backed up. An installation whose bundle is updated but which has not run
# migrate-to-sqlite.sh yet still runs on MongoDB, and is backed up from it.
SQLITE_STORE=0
[[ ${BREAKTEST_STORE:-} != sqlite ]] || SQLITE_STORE=1
MONITORING_DB_NAME=${MONITORING_DB_NAME:-breaktest_monitoring}
# Keep all existing local backups when upgrading from a config.env that did
# not have this setting. Fresh generated/sample configs set an explicit
# retention count.
LOCAL_BACKUP_RETENTION_COUNT=${LOCAL_BACKUP_RETENTION_COUNT:-0}
MAX_PARALLEL=${MAX_PARALLEL:-3}
BACKUP_DISK_HEADROOM_GB=${BACKUP_DISK_HEADROOM_GB:-5}
BACKUP_INSTALLATION_NAME=${BACKUP_INSTALLATION_NAME:-}

if ! [[ $LOCAL_BACKUP_RETENTION_COUNT =~ ^[0-9]+$ ]]; then
    printf '%s\n' 'ERROR: LOCAL_BACKUP_RETENTION_COUNT must be a non-negative integer' >&2
    exit 1
fi

if ! [[ $MAX_PARALLEL =~ ^[1-9][0-9]*$ ]]; then
    printf '%s\n' 'ERROR: MAX_PARALLEL must be a positive integer' >&2
    exit 1
fi

if ! [[ $BACKUP_DISK_HEADROOM_GB =~ ^[0-9]+$ ]]; then
    printf '%s\n' 'ERROR: BACKUP_DISK_HEADROOM_GB must be a non-negative integer' >&2
    exit 1
fi

if [[ ${HETZNER_STORAGE_ENABLED:-false} == true && -n $BACKUP_INSTALLATION_NAME ]]; then
    [[ $BACKUP_INSTALLATION_NAME =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
        || { printf '%s\n' 'ERROR: BACKUP_INSTALLATION_NAME must contain only letters, numbers, dots, underscores, and hyphens, and start with a letter or number' >&2; exit 1; }
    ((${#BACKUP_INSTALLATION_NAME} <= 64)) \
        || { printf '%s\n' 'ERROR: BACKUP_INSTALLATION_NAME must be at most 64 characters' >&2; exit 1; }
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

# Installations without TimescaleDB (TIMESCALEDB_ENABLED=false, the default for
# new installations) have no PostgreSQL data to dump, and no Grafana: it only
# runs with TimescaleDB, and a volume left from before is not backed up. Their
# backup is config.env, MongoDB and BreakTest DB. Anywhere else TimescaleDB
# may hold results that exist nowhere else, so a stopped TimescaleDB fails the
# backup instead of publishing an archive without them.
POSTGRES_BACKUP=1
POSTGRES_SKIP_REASON=
case "$(printf '%s' "${TIMESCALEDB_ENABLED:-}" | tr '[:upper:]' '[:lower:]')" in
    false|0|no|off)
        POSTGRES_BACKUP=0
        POSTGRES_SKIP_REASON='TIMESCALEDB_ENABLED=false'
        ;;
esac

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
    if (( POSTGRES_BACKUP == 1 )); then
        postgres_container_id=$("${DOCKER_COMPOSE[@]}" "${COMPOSE_ARGS[@]}" ps -q "$POSTGRES_CONTAINER" 2>/dev/null | head -n 1) || postgres_container_id=
        if [[ -n $postgres_container_id ]]; then
            POSTGRES_CONTAINER=$postgres_container_id
        else
            die "Compose service $POSTGRES_CONTAINER is not running; TimescaleDB may hold results that are not in BreakTest DB yet. Start it, or set TIMESCALEDB_ENABLED=false once nothing uses it"
        fi
    fi
    if (( SQLITE_STORE == 1 )); then
        BACKEND_CONTAINER=$(resolve_compose_container "$BACKEND_CONTAINER")
    else
        MONGO_CONTAINER=$(resolve_compose_container "$MONGO_CONTAINER")
    fi
else
    DOCKER_COMPOSE=()
    COMPOSE_ARGS=()
    if (( POSTGRES_BACKUP == 1 )) &&
        [[ $(docker inspect --format '{{.State.Running}}' "$POSTGRES_CONTAINER" 2>/dev/null) != true ]]; then
        die "container $POSTGRES_CONTAINER is not running; TimescaleDB may hold results that are not in BreakTest DB yet. Start it, or set TIMESCALEDB_ENABLED=false once nothing uses it"
    fi
fi

TIMESTAMP=${BACKUP_TIMESTAMP:-$(date +%Y%m%d_%H%M%S)}
[[ $TIMESTAMP =~ ^[0-9]{8}_[0-9]{6}$ ]] \
    || die 'BACKUP_TIMESTAMP must use YYYYMMDD_HHMMSS format'
BACKUP_BASENAME="full_backup_${TIMESTAMP}"
BACKUP_DIR="$BACKUP_PATH/$BACKUP_BASENAME"
PARTIAL_TARBALL="$BACKUP_PATH/${BACKUP_BASENAME}.tar.partial"
FINAL_TARBALL="$BACKUP_PATH/${BACKUP_BASENAME}.tar"
LATEST_LINK="$BACKUP_PATH/full_backup_latest.tar"
LATEST_TEMP="$BACKUP_PATH/.full_backup_latest.tar.$$"
LOCK_FILE="$BACKUP_PATH/.full_backup.lock"
LOCK_DIR="$BACKUP_PATH/.full_backup.lock.d"
ARCHIVE_LOCK_FILE="$BACKUP_PATH/.full_backup.archive.lock.$$"
ARCHIVE_LOCK_DIR="$BACKUP_PATH/.full_backup.archive.lock.d.$$"
LOCK_MODE=
RUN_SUCCESS=0
DATABASE_BACKUPS_STARTED=0
DATABASE_SESSIONS_TERMINATED=0
DB_PIDS=()
BACKUP_APP_PREFIX="breaktest_backup_${TIMESTAMP}_$$"

terminate_backup_database_sessions() {
    (( POSTGRES_BACKUP == 1 )) || return 0
    (( DATABASE_BACKUPS_STARTED == 1 )) || return 0
    (( DATABASE_SESSIONS_TERMINATED == 0 )) || return 0
    DATABASE_SESSIONS_TERMINATED=1

    # PGAPPNAME is assigned per dump below. Targeting this unique prefix avoids
    # terminating application queries or another installation's backup.
    docker exec -e PGPASSWORD="$POSTGRES_PASS" "$POSTGRES_CONTAINER" psql \
        -X -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" -U "$POSTGRES_USER" \
        -d postgres -v ON_ERROR_STOP=1 -At \
        -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name LIKE '${BACKUP_APP_PREFIX}%' AND pid <> pg_backend_pid();" \
        >/dev/null 2>&1 || true
}

stop_database_workers() {
    local pid

    terminate_backup_database_sessions
    for pid in "${DB_PIDS[@]:-}"; do
        [[ -n $pid ]] || continue
        kill -TERM "$pid" 2>/dev/null || true
        if command -v pkill >/dev/null 2>&1; then
            pkill -TERM -P "$pid" 2>/dev/null || true
        fi
    done
    for pid in "${DB_PIDS[@]:-}"; do
        [[ -n $pid ]] || continue
        wait "$pid" 2>/dev/null || true
    done
    DB_PIDS=()
}

handle_interrupt() {
    local signal_name=$1
    trap - HUP INT TERM
    log "Backup interrupted by $signal_name; stopping database dump workers"
    stop_database_workers
    exit 130
}

cleanup() {
    local exit_code=$?

    if (( RUN_SUCCESS == 0 )); then
        stop_database_workers
        [[ -z ${BACKUP_DIR:-} || ! -e $BACKUP_DIR ]] || rm -rf "$BACKUP_DIR"
        [[ -z ${PARTIAL_TARBALL:-} || ! -e $PARTIAL_TARBALL ]] || rm -f "$PARTIAL_TARBALL"
        [[ -z ${LATEST_TEMP:-} || ! -e $LATEST_TEMP ]] || rm -f "$LATEST_TEMP"
    fi

    [[ ! -e $ARCHIVE_LOCK_FILE ]] || rm -f "$ARCHIVE_LOCK_FILE"
    [[ ! -d $ARCHIVE_LOCK_DIR ]] || rmdir "$ARCHIVE_LOCK_DIR" 2>/dev/null || true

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

if ! mkdir "$BACKUP_DIR"; then
    die "backup directory already exists: $BACKUP_DIR"
fi
chmod 700 "$BACKUP_DIR"

log "Starting full backup: $TIMESTAMP"
if (( POSTGRES_BACKUP == 0 )); then
    log "Skipping PostgreSQL/TimescaleDB and Grafana backup: $POSTGRES_SKIP_REASON"
fi

validate_postgres_tools() {
    docker exec "$POSTGRES_CONTAINER" pg_dump --version >/dev/null 2>&1 \
        || die 'pg_dump is not available in the PostgreSQL container'
    docker exec "$POSTGRES_CONTAINER" pg_restore --version >/dev/null 2>&1 \
        || die 'pg_restore is not available in the PostgreSQL container'
}

backup_config_env() {
    local output_file="$BACKUP_DIR/config.env"

    log 'Backing up config.env'
    [[ -f config.env ]] || die 'config.env is missing'
    [[ -s config.env ]] || die 'config.env is empty'
    cp config.env "$output_file" || die 'failed to copy config.env into the backup'
    [[ -s $output_file ]] || die 'config.env backup is empty'
}

backup_grafana() {
    local volume_name=$1
    local output_file="$BACKUP_DIR/grafana_data.tar.gz"

    log 'Backing up Grafana volume'
    if ! docker volume inspect "$volume_name" >/dev/null 2>&1; then
        log "WARNING: Grafana volume not found: $volume_name; skipping Grafana backup"
        return 0
    fi
    docker run --rm --log-driver=none -v "$volume_name":/source:ro alpine:latest \
        tar czf - -C /source . >"$output_file" 2>/dev/null \
        || die 'Grafana backup failed'
    [[ -s $output_file ]] || die 'Grafana backup is empty'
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
    local output_file="$BACKUP_DIR/breaktest_db_data.tar"

    if [[ -z ${BREAKTEST_DB_DATA_PATH:-} ]] && ! docker volume inspect "$volume_name" >/dev/null 2>&1; then
        # Without a PostgreSQL backup every result lives in BreakTest DB.
        (( POSTGRES_BACKUP == 1 )) || die "BreakTest DB volume not found: $volume_name; it holds all results, so the backup cannot be complete"
        log "BreakTest DB volume not found: $volume_name; skipping BreakTest DB backup"
        return 0
    fi
    log 'Backing up BreakTest DB results'
    # Bundles are already zstd-compressed; do not compress them again.
    image=$(breaktest_db_backup_image)
    if docker run --rm --log-driver=none --entrypoint breaktest-db "$image" --help 2>/dev/null | grep -q 'backup ROOT'; then
        docker run --rm --log-driver=none -v "$volume_name":/source:ro --entrypoint breaktest-db \
            "$image" backup /source >"$output_file" || die 'BreakTest DB backup failed'
        [[ -s $output_file ]] || die 'BreakTest DB backup is empty'
        return 0
    fi
    # A store image from before the backup command, or the public Python image
    # used when no store container exists, writes the same archive with Python.
    docker run --rm -i --log-driver=none -v "$volume_name":/source:ro --entrypoint python3 \
        "$image" - >"$output_file" <<'PYBACKUP' || die 'BreakTest DB backup failed'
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
    [[ -s $output_file ]] || die 'BreakTest DB backup is empty'
}

breaktest_db_volume_bytes() {
    local volume_name=$1 kib
    if [[ -z ${BREAKTEST_DB_DATA_PATH:-} ]]; then
        docker volume inspect "$volume_name" >/dev/null 2>&1 || { printf '0\n'; return 0; }
    fi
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

backup_mongodb() {
    local output_file="$BACKUP_DIR/mongodb_export.archive.gz"

    log 'Backing up MongoDB'
    [[ -n $MONGO_PASS ]] || die 'MongoDB password is not configured'
    docker exec "$MONGO_CONTAINER" mongodump \
        --authenticationDatabase admin \
        --username "$MONGO_USER" \
        --password "$MONGO_PASS" \
        --db "$MONGO_DB" \
        --archive --gzip >"$output_file" 2>/dev/null \
        || die 'MongoDB backup failed'
    [[ -s $output_file ]] || die 'MongoDB backup is empty'
}

# The running backend writes a consistent copy of its database and files and
# streams it as a tar archive. Files are already compressed and encrypted.
backup_backend_store() {
    local output_file="$BACKUP_DIR/backend_store.tar"
    local error_file="$BACKUP_DIR/.backend_store.stderr"

    log 'Backing up the embedded metadata and file store'
    docker exec "$BACKEND_CONTAINER" /breaktest-backend-api store backup - \
        >"$output_file" 2>"$error_file" \
        || { log_command_error backend_store 'store backup' "$error_file"; die 'embedded store backup failed'; }
    rm -f "$error_file"
    [[ -s $output_file ]] || die 'embedded store backup is empty'
    tar -tf "$output_file" 2>/dev/null | grep -Eq '(^|/)breaktest\.sqlite$' \
        || die 'embedded store backup holds no database'
}

backup_database() {
    local dbname=$1
    local dump_file="$BACKUP_DIR/${dbname}_backup.dump"
    local pg_dump_error="$BACKUP_DIR/.${dbname}.pg_dump.stderr"
    local pg_restore_error="$BACKUP_DIR/.${dbname}.pg_restore.stderr"
    local started_at finished_at duration_seconds dump_size exit_code
    local app_name="${BACKUP_APP_PREFIX}_${dbname}"

    log "Backing up database: $dbname"
    started_at=$(date +%s)
    set +e
    docker exec -e PGPASSWORD="$POSTGRES_PASS" -e PGAPPNAME="$app_name" \
        "$POSTGRES_CONTAINER" pg_dump \
        -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" -U "$POSTGRES_USER" \
        -d "$dbname" -F c >"$dump_file" 2>"$pg_dump_error"
    exit_code=$?
    set -e
    if (( exit_code != 0 )); then
        rm -f "$dump_file"
        log "pg_dump failed: $dbname (exit $exit_code)"
        log_command_error "$dbname" pg_dump "$pg_dump_error"
        rm -f "$pg_dump_error"
        return 1
    fi
    log_command_error "$dbname" pg_dump "$pg_dump_error"
    rm -f "$pg_dump_error"
    if [[ ! -s $dump_file ]]; then
        rm -f "$dump_file"
        log "Database dump is empty: $dbname"
        return 1
    fi

    set +e
    docker exec -i "$POSTGRES_CONTAINER" pg_restore --list \
        <"$dump_file" >/dev/null 2>"$pg_restore_error"
    exit_code=$?
    set -e
    if (( exit_code != 0 )); then
        rm -f "$dump_file"
        log "pg_restore validation failed: $dbname (exit $exit_code)"
        log_command_error "$dbname" pg_restore "$pg_restore_error"
        rm -f "$pg_restore_error"
        return 1
    fi
    log_command_error "$dbname" pg_restore "$pg_restore_error"
    rm -f "$pg_restore_error"

    if ! append_database_dump "$dbname"; then
        rm -f "$dump_file"
        log "Failed to append database dump: $dbname"
        return 1
    fi

    dump_size=$(wc -c <"$dump_file" | tr -d '[:space:]')
    rm -f "$dump_file" || {
        log "Failed to remove temporary database dump: $dbname"
        return 1
    }
    finished_at=$(date +%s)
    duration_seconds=$((finished_at - started_at))
    log "Database backup completed: $dbname (${dump_size} bytes, ${duration_seconds}s)"
}

log_command_error() {
    local dbname=$1 command_name=$2 error_file=$3 line

    [[ -s $error_file ]] || return 0
    while IFS= read -r line || [[ -n $line ]]; do
        log "$command_name[$dbname]: $line"
    done < <(tail -n 50 "$error_file")
}

append_database_dump_unlocked() {
    local dbname=$1
    local archive_member="$BACKUP_BASENAME/${dbname}_backup.dump"

    tar --append --file="$PARTIAL_TARBALL" -C "$BACKUP_PATH" \
        "$archive_member" >/dev/null 2>&1
}

append_database_dump() {
    local dbname=$1
    local dump_file="$BACKUP_DIR/${dbname}_backup.dump"
    local status=0

    [[ -s $dump_file ]] || return 1
    if command -v flock >/dev/null 2>&1; then
        (
            exec 8>"$ARCHIVE_LOCK_FILE"
            flock -x 8
            append_database_dump_unlocked "$dbname"
        ) || status=$?
    else
        while ! mkdir "$ARCHIVE_LOCK_DIR" 2>/dev/null; do
            sleep 0.1
        done
        append_database_dump_unlocked "$dbname" || status=$?
        rmdir "$ARCHIVE_LOCK_DIR" 2>/dev/null || true
    fi
    return "$status"
}

get_dynamic_db_list() {
    # One "dbname|customer name|customer id" line per customer database.
    if (( SQLITE_STORE == 1 )); then
        docker exec "$BACKEND_CONTAINER" /breaktest-backend-api store timescaledb-databases
        return
    fi
    # Read with mongosh in the MongoDB container (the backend image has no shell).
    docker exec "$MONGO_CONTAINER" mongosh --quiet \
        --authenticationDatabase admin \
        --username "$MONGO_USER" \
        --password "$MONGO_PASS" \
        "$MONGO_DB" --eval '
db.customers.find({}, {name: 1}).forEach(function (customer) {
    var id = customer._id.toString().replace(/^ObjectId\("(.*)"\)$/, "$1");
    if (customer._id.str) { id = customer._id.str; }
    var name = customer.name || "";
    var tsdb = db.timescaledb.findOne({customer_id: id, default: true}) ||
               db.timescaledb.findOne({customer_id: id});
    var dbname = tsdb && tsdb.database ? tsdb.database : name.toLowerCase();
    if (dbname) { print(dbname + "|" + name + "|" + id); }
});' 2>/dev/null
}

parse_db_list() {
    local raw_list=$1
    local line dbname

    while IFS= read -r line || [[ -n $line ]]; do
        [[ -z $line ]] && continue
        if [[ $line == *'|'* ]]; then
            IFS='|' read -r dbname _ _ <<<"$line"
        else
            # A whitespace-separated DB_LIST is convenient for simple callers.
            for dbname in $line; do
                register_database "$dbname"
            done
            continue
        fi
        register_database "$dbname"
    done <<<"$raw_list"
}

register_database() {
    local dbname=$1
    local existing

    [[ -n $dbname ]] || return 0
    [[ $dbname != */* ]] || die "invalid database name: $dbname"
    if ((${#DB_NAMES[@]} > 0)); then
        for existing in "${DB_NAMES[@]}"; do
            if [[ $existing == "$dbname" ]]; then
                log "WARNING: duplicate database in DB_LIST: $dbname; skipping duplicate"
                return 0
            fi
        done
    fi
    DB_NAMES+=("$dbname")
}

ensure_database() {
    local dbname=$1
    local existing

    if ((${#DB_NAMES[@]} > 0)); then
        for existing in "${DB_NAMES[@]}"; do
            [[ $existing != "$dbname" ]] || return 0
        done
    fi
    register_database "$dbname"
}

database_size_bytes() {
    local dbname=$1

    docker exec -e PGPASSWORD="$POSTGRES_PASS" "$POSTGRES_CONTAINER" psql \
        -X -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" -U "$POSTGRES_USER" \
        -d "$dbname" -v ON_ERROR_STOP=1 -At \
        -c 'SELECT pg_database_size(current_database());' 2>/dev/null
}

preflight_disk_space() {
    local dbname size_bytes
    local total_database_bytes=0
    local available_kb available_bytes required_bytes
    local gib=$((1024 * 1024 * 1024))

    if (( POSTGRES_BACKUP == 1 )); then
        [[ -n $POSTGRES_PASS ]] || die 'PostgreSQL password is not configured'
        for dbname in "${DB_NAMES[@]}"; do
            size_bytes=$(database_size_bytes "$dbname") \
                || die "failed to determine database size: $dbname"
            [[ $size_bytes =~ ^[0-9]+$ ]] \
                || die "invalid database size returned for $dbname"
            total_database_bytes=$((total_database_bytes + size_bytes))
        done
    fi

    available_kb=$(df -Pk "$BACKUP_PATH" | awk 'NR == 2 { print $4 }') \
        || die 'failed to determine available backup disk space'
    [[ $available_kb =~ ^[0-9]+$ ]] \
        || die 'invalid available disk space reported for backup path'
    available_bytes=$((available_kb * 1024))
    size_bytes=$(breaktest_db_volume_bytes "$BREAKTEST_DB_VOLUME") \
        || die 'failed to determine BreakTest DB volume size'
    total_database_bytes=$((total_database_bytes + size_bytes))
    required_bytes=$((total_database_bytes + BACKUP_DISK_HEADROOM_GB * gib))

    log "Disk preflight: $(((available_bytes + gib - 1) / gib)) GiB available; $(((required_bytes + gib - 1) / gib)) GiB required (${BACKUP_DISK_HEADROOM_GB} GiB headroom)"
    (( available_bytes >= required_bytes )) \
        || die 'insufficient free disk space for full backup'
}

wait_for_one_database_worker() {
    local completed_pid='' status=0 pid
    local -a remaining_pids=()

    if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )); then
        if wait -n -p completed_pid "${DB_PIDS[@]}"; then
            status=0
        else
            status=$?
        fi
    else
        # Portable wait-any fallback for older Bash versions. jobs -pr only
        # reports workers that are still running, so a completed worker can be
        # reaped without blocking behind the first long-running dump.
        local running_pid is_running
        while [[ -z $completed_pid ]]; do
            for pid in "${DB_PIDS[@]}"; do
                is_running=0
                for running_pid in $(jobs -pr); do
                    if [[ $running_pid == "$pid" ]]; then
                        is_running=1
                        break
                    fi
                done
                if (( is_running == 0 )); then
                    completed_pid=$pid
                    break
                fi
            done
            [[ -n $completed_pid ]] || sleep 0.1
        done
        if wait "$completed_pid"; then
            status=0
        else
            status=$?
        fi
    fi

    [[ -n $completed_pid ]] || return 1
    for pid in "${DB_PIDS[@]}"; do
        [[ $pid == "$completed_pid" ]] || remaining_pids+=("$pid")
    done
    DB_PIDS=("${remaining_pids[@]+"${remaining_pids[@]}"}")
    return "$status"
}

verify_member_once() {
    local archive=$1
    local member=$2
    local count

    count=$(tar -tf "$archive" 2>/dev/null | awk -F/ -v member="$member" \
        '$NF == member { count++ } END { print count + 0 }') \
        || die "cannot inspect tar archive while checking $member"
    [[ $count -eq 1 ]] || die "expected exactly one tar member named $member, found $count"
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
fi
backup_config_env

DB_NAMES=()
if (( POSTGRES_BACKUP == 1 )); then
    validate_postgres_tools
    if [[ ${DB_LIST+x} == x ]]; then
        parse_db_list "$DB_LIST"
    else
        DB_LIST=$(get_dynamic_db_list) \
            || die 'failed to retrieve the customer database list'
        parse_db_list "$DB_LIST"
        register_database postgres
    fi

    # The shared monitoring database is not part of the customer list, but it is
    # part of the installation backup and must be included explicitly.
    ensure_database "$MONITORING_DB_NAME"
fi
preflight_disk_space

if (( POSTGRES_BACKUP == 1 )); then
    backup_grafana "${COMPOSE_PROJECT_NAME}_grafana_data"
fi
if (( SQLITE_STORE == 1 )); then
    backup_backend_store
else
    backup_mongodb
fi
backup_breaktest_db "$BREAKTEST_DB_VOLUME"

tar -cf "$PARTIAL_TARBALL" -C "$BACKUP_PATH" "$BACKUP_BASENAME" \
    >/dev/null 2>&1 || die 'failed to create partial tar archive'

DB_FAILURE=0
if ((${#DB_NAMES[@]} > 0)); then
    DATABASE_BACKUPS_STARTED=1
    for dbname in "${DB_NAMES[@]}"; do
        while ((${#DB_PIDS[@]} >= MAX_PARALLEL)); do
            if ! wait_for_one_database_worker; then
                DB_FAILURE=1
            fi
        done
        backup_database "$dbname" &
        DB_PIDS+=("$!")
    done

    while ((${#DB_PIDS[@]} > 0)); do
        if ! wait_for_one_database_worker; then
            DB_FAILURE=1
        fi
    done
    DATABASE_BACKUPS_STARTED=0
fi

((DB_FAILURE == 0)) || die 'one or more database backups failed'

verify_member_once "$PARTIAL_TARBALL" 'config.env'
if [[ -s "$BACKUP_DIR/grafana_data.tar.gz" ]]; then
    verify_member_once "$PARTIAL_TARBALL" 'grafana_data.tar.gz'
fi
if (( SQLITE_STORE == 1 )); then
    verify_member_once "$PARTIAL_TARBALL" 'backend_store.tar'
else
    verify_member_once "$PARTIAL_TARBALL" 'mongodb_export.archive.gz'
fi
if [[ -s "$BACKUP_DIR/breaktest_db_data.tar" ]]; then
    verify_member_once "$PARTIAL_TARBALL" 'breaktest_db_data.tar'
fi
if ((${#DB_NAMES[@]} > 0)); then
    for dbname in "${DB_NAMES[@]}"; do
        verify_member_once "$PARTIAL_TARBALL" "${dbname}_backup.dump"
    done
fi

# This is the final structural check before the archive becomes publishable.
tar -tf "$PARTIAL_TARBALL" >/dev/null 2>&1 \
    || die 'partial tar archive is corrupt'

mv -f "$PARTIAL_TARBALL" "$FINAL_TARBALL" \
    || die 'failed to publish timestamped backup archive'
chmod 600 "$FINAL_TARBALL" \
    || die 'failed to secure timestamped backup archive permissions'

if [[ ${HETZNER_STORAGE_ENABLED:-false} == true ]]; then
    [[ -n ${HETZNER_STORAGE_HOST:-} && -n ${HETZNER_STORAGE_USER:-} ]] \
        || die 'Hetzner storage host and user must be configured'
    HETZNER_STORAGE_PATH=${HETZNER_STORAGE_PATH:-backups}
    HETZNER_STORAGE_SSH_PORT=${HETZNER_STORAGE_SSH_PORT:-23}
    if [[ -n $BACKUP_INSTALLATION_NAME ]]; then
        REMOTE_BACKUP_PATH="${HETZNER_STORAGE_PATH%/}/$BACKUP_INSTALLATION_NAME"
    else
        # Preserve the pre-installation-name location for existing configs.
        REMOTE_BACKUP_PATH="${HETZNER_STORAGE_PATH%/}"
        log 'WARNING: BACKUP_INSTALLATION_NAME is unset; using the legacy Hetzner backup path.'
    fi
    REMOTE_FINAL_PATH="$REMOTE_BACKUP_PATH/$(basename "$FINAL_TARBALL")"
    REMOTE_PARTIAL_PATH="$REMOTE_BACKUP_PATH/.$(basename "$FINAL_TARBALL").partial.$$"

    if [[ -n ${HETZNER_STORAGE_SSH_KEY:-} ]]; then
        RSYNC_SSH_CMD="ssh -p $HETZNER_STORAGE_SSH_PORT -i $HETZNER_STORAGE_SSH_KEY"
        ssh -p "$HETZNER_STORAGE_SSH_PORT" -i "$HETZNER_STORAGE_SSH_KEY" \
            "$HETZNER_STORAGE_USER@$HETZNER_STORAGE_HOST" \
            "mkdir -p \"$REMOTE_BACKUP_PATH\"" >/dev/null 2>&1 \
            || die 'failed to create Hetzner backup directory'
        REMOTE_SSH_ARGS=(-p "$HETZNER_STORAGE_SSH_PORT" -i "$HETZNER_STORAGE_SSH_KEY")
    else
        RSYNC_SSH_CMD="ssh -p $HETZNER_STORAGE_SSH_PORT"
        ssh -p "$HETZNER_STORAGE_SSH_PORT" \
            "$HETZNER_STORAGE_USER@$HETZNER_STORAGE_HOST" \
            "mkdir -p \"$REMOTE_BACKUP_PATH\"" >/dev/null 2>&1 \
            || die 'failed to create Hetzner backup directory'
        REMOTE_SSH_ARGS=(-p "$HETZNER_STORAGE_SSH_PORT")
    fi

    rsync -a -e "$RSYNC_SSH_CMD" "$FINAL_TARBALL" \
        "$HETZNER_STORAGE_USER@$HETZNER_STORAGE_HOST:$REMOTE_PARTIAL_PATH" \
        >/dev/null 2>&1 || die 'failed to upload backup to Hetzner Storage Box'
    ssh "${REMOTE_SSH_ARGS[@]}" "$HETZNER_STORAGE_USER@$HETZNER_STORAGE_HOST" \
        "mv -f \"$REMOTE_PARTIAL_PATH\" \"$REMOTE_FINAL_PATH\" && chmod 600 \"$REMOTE_FINAL_PATH\"" \
        >/dev/null 2>&1 || die 'failed to publish backup on Hetzner Storage Box'
fi

ln -s "$(basename "$FINAL_TARBALL")" "$LATEST_TEMP" \
    || die 'failed to create temporary latest symlink'
if ! mv -Tf "$LATEST_TEMP" "$LATEST_LINK" >/dev/null 2>&1; then
    # BSD mv has no -T; its -f rename is still atomic for this exact target.
    mv -f "$LATEST_TEMP" "$LATEST_LINK" \
        || die 'failed to atomically update latest symlink'
fi

run_retention
rm -rf "$BACKUP_DIR"
RUN_SUCCESS=1
log "Backup completed successfully: $FINAL_TARBALL"
