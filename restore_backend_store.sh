#!/bin/bash
# Restore the backend's embedded metadata and file store from a full_backup.sh
# archive made with BREAKTEST_STORE=sqlite. The backend data volume must not
# hold a database yet: restore into a new installation, or move the old
# volume away first. Restore BreakTest DB results from the same archive with
# restore_breaktest_db.sh.
#
# Usage: ./restore_backend_store.sh backups/full_backup_YYYYmmdd_HHMMSS.tar
set -Eeuo pipefail
umask 077

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ $# -eq 1 ]] || die "usage: $0 <full_backup archive>"
ARCHIVE=$1
[[ -f $ARCHIVE ]] || die "archive not found: $ARCHIVE"
if [[ -f config.env ]]; then
    # shellcheck disable=SC1091
    source config.env
fi
# Same project and volume naming as start.sh and docker-compose.yaml.
# The project start.sh runs: the bundle sets BREAKTEST_COMPOSE_PROJECT_NAME,
# a source checkout COMPOSE_PROJECT_NAME; both default to breaktest.
COMPOSE_PROJECT_NAME=${BREAKTEST_COMPOSE_PROJECT_NAME:-${COMPOSE_PROJECT_NAME:-breaktest}}
VOLUME="${BACKEND_DATA_VOLUME_NAME:-${COMPOSE_PROJECT_NAME}_backend_data}"
# The restore runs the backend image this installation runs: a self-host
# bundle pins it in version.env (registry from config.env; BREAKTEST_VERSION
# in config.env overrides every image, as in start.sh). A source checkout
# uses its locally built image.
if [[ -f version.env ]]; then
    set -a
    # shellcheck disable=SC1091
    source version.env
    if [[ -f config.env ]]; then
        # shellcheck disable=SC1091
        source config.env
    fi
    set +a
    backend_version=${BREAKTEST_BACKEND_VERSION:-${BREAKTEST_VERSION:-}}
    if [[ -f config.env ]] && grep -q '^BREAKTEST_VERSION=..*' config.env; then
        backend_version=$BREAKTEST_VERSION
    fi
    [[ -n $backend_version ]] || die 'version.env pins no backend version'
    DEFAULT_IMAGE="${BREAKTEST_IMAGE_REGISTRY:-breakingit}/breaktest-backend:${backend_version}"
else
    DEFAULT_IMAGE="breaktest-backend:${BREAKTEST_IMAGE_TAG:-latest}"
fi
IMAGE=${BREAKTEST_BACKEND_IMAGE:-$DEFAULT_IMAGE}

member=$(tar -tf "$ARCHIVE" | grep '/backend_store\.tar$' || true)
[[ -n $member ]] || die 'this backup contains no embedded store; it was made on MongoDB (restore mongodb_export.archive.gz with mongorestore)'
[[ $(printf '%s\n' "$member" | wc -l) -eq 1 ]] || die 'archive has more than one embedded store member'

# A running backend holds the volume; the restore needs it to itself.
running=$(docker ps -q --filter "volume=$VOLUME")
[[ -z $running ]] || die "stop the backend first: a running container uses $VOLUME"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/backend-store-restore.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
tar -xf "$ARCHIVE" -C "$WORK" "$member"
docker volume inspect "$VOLUME" >/dev/null 2>&1 || docker volume create "$VOLUME" >/dev/null
# The command refuses a volume that already holds a database.
docker run --rm -i --log-driver=none \
    --user "${BACKEND_NATIVE_UID:-0}:${BACKEND_NATIVE_GID:-0}" \
    -e BREAKTEST_DATA_DIR=/data/backend -v "$VOLUME":/data/backend \
    "$IMAGE" store restore - <"$WORK/$member"
printf 'Embedded store restore completed into %s\n' "$VOLUME"
if ! grep -q '^BREAKTEST_STORE=sqlite[[:space:]]*$' config.env 2>/dev/null; then
    printf 'Set BREAKTEST_STORE=sqlite in config.env before starting BreakTest.\n'
fi
