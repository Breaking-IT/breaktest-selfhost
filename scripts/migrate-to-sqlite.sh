#!/usr/bin/env bash
# Moves this installation from MongoDB to the backend's embedded store and
# starts the current release, which no longer runs on MongoDB. Run it once,
# from the installation directory, or let ./upgrade.sh invoke it:
#
#   ./scripts/migrate-to-sqlite.sh
#
# 1. Updates the bundle (git pull), as upgrade.sh does.
# 2. Checks MongoDB, the TimescaleDB results copy and free disk space, while
#    the installation keeps running.
# 3. Stops BreakTest, backs MongoDB up with mongodump into BACKUP_PATH, and
#    copies metadata and files into the embedded store.
# 4. Stops MongoDB, writes BREAKTEST_STORE=sqlite to config.env and starts the
#    release with ./upgrade.sh.
#
# MongoDB's data stays in its Docker volume until you remove it.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=config-helpers.sh
source ./config-helpers.sh
# shellcheck source=sqlite-migration.sh
source ./scripts/sqlite-migration.sh

PROJECT_NAME=""
UPDATE_BUNDLE=true
ASSUME_YES=false
ORIGINAL_ARGS=("$@")

usage() {
  cat <<'EOF'
Usage: ./scripts/migrate-to-sqlite.sh [--project-name name] [--no-bundle-update] [--yes]

  --project-name name
                Docker Compose project name of the installation
  --no-bundle-update
                Skip updating the bundle itself (git pull)
  --yes         Do not ask for confirmation
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --project-name)
      PROJECT_NAME="${2:-}"
      if [ -z "$PROJECT_NAME" ]; then
        usage
        exit 1
      fi
      shift 2
      ;;
    --no-bundle-update)
      UPDATE_BUNDLE=false
      shift
      ;;
    --yes)
      ASSUME_YES=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [ ! -f config.env ]; then
  echo "config.env not found: run this from the installation directory." >&2
  exit 1
fi

if docker compose version >/dev/null 2>&1; then
  DOCKER_COMPOSE="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
  DOCKER_COMPOSE="docker-compose"
else
  echo "Error: neither 'docker compose' nor 'docker-compose' found" >&2
  exit 1
fi

UPGRADE_ARGS=(--no-bundle-update)
if [ -n "$PROJECT_NAME" ]; then
  UPGRADE_ARGS+=(--project-name "$PROJECT_NAME")
fi

if grep -q '^BREAKTEST_STORE=sqlite$' config.env; then
  echo "This installation already runs on the embedded store; upgrading as usual."
  exec ./upgrade.sh "${UPGRADE_ARGS[@]}"
fi

if [ "$UPDATE_BUNDLE" = true ]; then
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "Updating bundle..."
    git pull --ff-only
    # Continue with the downloaded scripts.
    exec bash ./scripts/migrate-to-sqlite.sh "${ORIGINAL_ARGS[@]}" --no-bundle-update
  else
    echo "Warning: not a git checkout; skipping bundle update."
  fi
fi

bt_migration_rollback_hint() {
  echo "MongoDB is unchanged. To keep running the previous release:" >&2
  # The bundle before this release is the parent of the commit that took
  # MongoDB out of docker-compose.yaml, however the bundle was updated
  # (./upgrade.sh may have pulled it before this script ran).
  local removed previous=""
  removed=$(git log -1 --format=%H -S'mongodb:' -- docker-compose.yaml 2>/dev/null) || removed=""
  if [ -n "$removed" ] && ! grep -q '^  mongodb:' docker-compose.yaml; then
    previous=$(git rev-parse --short "${removed}^" 2>/dev/null) || previous=""
  fi
  if [ -n "$previous" ]; then
    echo "  git checkout ${previous} && ./start.sh" >&2
  else
    echo "  return to the bundle you ran before and run ./start.sh" >&2
  fi
}

ENV_ARGS=()
if [ -f version.env ]; then
  ENV_ARGS+=(--env-file version.env)
fi
ENV_ARGS+=(--env-file config.env)

set -a
if [ -f version.env ]; then
  # shellcheck disable=SC1091
  source version.env
fi
# shellcheck disable=SC1091
source config.env
set +a
bt_require_breaktest_db config.env
bt_configure_timescaledb config.env
bt_apply_image_version_overrides config.env
bt_configure_public_runtime config.env

PROJECT_NAME="${PROJECT_NAME:-${BREAKTEST_COMPOSE_PROJECT_NAME:-breaktest}}"
LOAD_GENERATOR_CONTAINER_NETWORK="${PROJECT_NAME}_breaktest-network"
export LOAD_GENERATOR_CONTAINER_NETWORK
COMPOSE_FILES=(-f docker-compose.yaml)
if bt_uses_https_compose; then
  COMPOSE_FILES+=(-f docker-compose.https.yaml)
fi
# The installation's MongoDB, for this one move.
COMPOSE_FILES+=(-f docker-compose.mongodb-migration.yaml)
BACKUP_DIR="${BACKUP_PATH:-./backups}"

cat <<TEXT
This moves BreakTest's metadata and files from MongoDB into the backend's
embedded store, and starts ${BREAKTEST_VERSION:-the new release}, which no longer uses MongoDB.
BreakTest is stopped during the move; running tests are interrupted.
A MongoDB backup is written to ${BACKUP_DIR}, and MongoDB's volume is kept.
TEXT
if bt_timescaledb_enabled; then
  echo "After verification, TimescaleDB, pg-proxy and Grafana will stop. Their volumes are kept."
fi
if [ "$ASSUME_YES" != true ]; then
  if [ ! -t 0 ]; then
    echo "Run it in a terminal to confirm, or pass --yes." >&2
    exit 1
  fi
  printf 'Continue? [y/N]: '
  read -r answer || answer=""
  case "$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')" in
    y|yes) ;;
    *)
      echo "Nothing was changed."
      exit 1
      ;;
  esac
fi

# Pull before stopping anything, so the stop lasts only as long as the copy.
$DOCKER_COMPOSE "${ENV_ARGS[@]}" "${COMPOSE_FILES[@]}" -p "$PROJECT_NAME" pull

bt_migrate_to_sqlite config.env "$BACKUP_DIR" "$PROJECT_NAME" \
  $DOCKER_COMPOSE "${ENV_ARGS[@]}" "${COMPOSE_FILES[@]}" -p "$PROJECT_NAME"

if bt_timescaledb_enabled; then
  bt_set_env_value config.env TIMESCALEDB_ENABLED false
fi

echo "Starting ${BREAKTEST_VERSION:-the new release}..."
./upgrade.sh "${UPGRADE_ARGS[@]}"
