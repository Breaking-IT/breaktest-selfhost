#!/bin/bash
# The one-time move of an installation's metadata and files from MongoDB into
# the backend's embedded store. Used by deploy/selfhost/scripts/migrate-to-sqlite.sh
# and by a source checkout's `./start.sh --migrate-to-sqlite`, after
# config-helpers.sh. See docs/embedded-metadata-storage-plan.md.
#
# Nothing in MongoDB changes except a marker that says the data moved, so the
# previous release can still be started on it until the operator removes the
# MongoDB volume.

# Prints how to go back to the previous release. Callers may override it.
bt_migration_rollback_hint() {
  echo "MongoDB is unchanged. To keep running the previous release, return to its bundle and run ./start.sh." >&2
}

bt_migration_failed() {
  echo "Error: $1" >&2
  bt_migration_rollback_hint
  return 1
}

# The running MongoDB container of the project, started if it is not running.
# Arguments: the Compose command.
bt_migration_mongodb() {
  local container
  container=$("$@" ps -q mongodb 2>/dev/null) || container=""
  if [ -z "$container" ]; then
    "$@" up -d --no-deps --wait mongodb >/dev/null || return 1
    container=$("$@" ps -q mongodb 2>/dev/null) || return 1
  fi
  [ -n "$container" ] || return 1
  printf '%s\n' "$container"
}

# Stops every container of the project except MongoDB.
bt_migration_stop_breaktest() {
  local project="$1" id service
  for id in $(docker ps -q --filter "label=com.docker.compose.project=$project"); do
    service=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$id" 2>/dev/null) || service=""
    [ "$service" = mongodb ] && continue
    docker stop "$id" >/dev/null || return 1
  done
}

# Usage: bt_migrate_to_sqlite CONFIG_FILE BACKUP_DIR PROJECT COMPOSE_COMMAND...
#
# COMPOSE_COMMAND renders this release with docker-compose.mongodb-migration.yaml
# added, so it has the new backend image and the installation's MongoDB. Its
# images must already be pulled or built. On success BREAKTEST_STORE=sqlite is
# in CONFIG_FILE, MongoDB is stopped, and the caller starts the release.
bt_migrate_to_sqlite() {
  local config_file="$1" backup_dir="$2" project="$3"
  shift 3
  local mongodb state data_kb free_kb dump report
  if grep -q '^BREAKTEST_STORE=sqlite$' "$config_file"; then
    echo "This installation already runs on the embedded store."
    return 0
  fi
  if [ -z "${MONGO_INITDB_ROOT_PASSWORD:-}" ]; then
    echo "Error: MONGO_INITDB_ROOT_PASSWORD is not set in $config_file, so MongoDB cannot be read." >&2
    return 1
  fi

  # Checks first, while the installation still runs as before.
  mongodb=$(bt_migration_mongodb "$@") || {
    echo "Error: MongoDB did not start. Nothing was changed." >&2
    return 1
  }
  if bt_timescaledb_enabled; then
    # The results-migration service writes its progress and each customer's
    # switch to MongoDB. Those writes must be in MongoDB before it is copied.
    state=$(bt_results_copy_state "$mongodb") || {
      echo "Cannot verify the results copy. Resolve the MongoDB error above before migrating." >&2
      return 1
    }
    if [ "$state" != done ]; then
      cat >&2 <<TEXT
Error: the copy of TimescaleDB results to BreakTest DB is not finished (state: ${state:-none}).
Nothing was changed; the running installation keeps copying. Run this again
once the Customers page shows every result copied.
TEXT
      return 1
    fi
  fi
  mkdir -p "$backup_dir"
  data_kb=$(docker exec "$mongodb" du -sk /data/db | cut -f1) || data_kb=0
  free_kb=$(df -Pk "$backup_dir" | awk 'NR == 2 { print $4 }') || free_kb=0
  # The compressed dump and the embedded store together stay well below twice
  # MongoDB's size on disk.
  if [ "${free_kb:-0}" -lt $((${data_kb:-0} * 2)) ]; then
    echo "Error: $backup_dir has ${free_kb} KB free; the move needs about $((data_kb * 2)) KB (twice MongoDB's ${data_kb} KB). Nothing was changed." >&2
    return 1
  fi

  echo "Stopping BreakTest; MongoDB keeps running for the copy..."
  bt_migration_stop_breaktest "$project" || {
    bt_migration_failed "could not stop BreakTest."
    return 1
  }

  # Check again without writers before committing to the SQLite snapshot.
  if bt_timescaledb_enabled && [ "$(bt_results_copy_state "$mongodb")" != done ]; then
    bt_migration_failed "the results copy changed during shutdown. Resume it before retrying."
    return 1
  fi
  dump="$backup_dir/mongodb-before-sqlite-$(date +%Y%m%d_%H%M%S).archive.gz"
  echo "Backing up MongoDB to $dump ..."
  if ! docker exec "$mongodb" mongodump --authenticationDatabase admin \
      --username "${MONGO_INITDB_ROOT_USERNAME:-admin}" --password "$MONGO_INITDB_ROOT_PASSWORD" \
      --db "${MONGO_DATABASE:-breakingit}" --archive --gzip >"$dump" 2>"$dump.log" || [ ! -s "$dump" ]; then
    echo "mongodump said:" >&2
    tail -n 20 "$dump.log" >&2
    rm -f "$dump" "$dump.log"
    bt_migration_failed "the MongoDB backup failed."
    return 1
  fi
  rm -f "$dump.log"

  echo "Copying metadata and files into the embedded store..."
  output="$backup_dir/.store-migrate.out"
  if "$@" run --rm --no-deps -T backend store migrate >"$output"; then
    report=$(tail -n 1 "$output")
    rm -f "$output"
    echo "Copied: $report"
    case "$report" in
      *'"problems":[]'*|*'"already_migrated":true'*) ;;
      *) echo "Warning: some documents were copied with the problems listed above; MongoDB and the backup still hold them as they were." >&2 ;;
    esac
  else
    cat "$output" >&2
    rm -f "$output"
    # The copy publishes the store as its last step. If the command failed
    # after that (killed, output lost), the store is complete and in charge.
    status=$("$@" run --rm --no-deps -T backend store status 2>/dev/null | tail -n 1) || status=""
    case "$status" in
      *'"migrated":true'*)
        echo "Warning: store migrate did not exit cleanly, but the embedded store is complete and published; continuing with it." >&2 ;;
      *)
        bt_migration_failed "the copy failed; the embedded store was not published."
        return 1 ;;
    esac
  fi

  "$@" stop mongodb >/dev/null 2>&1 || true
  "$@" rm -f mongodb >/dev/null 2>&1 || true
  bt_set_env_value "$config_file" BREAKTEST_STORE sqlite
  export BREAKTEST_STORE=sqlite
  cat <<TEXT
Metadata and files are now in the embedded store (BREAKTEST_STORE=sqlite in $config_file).
MongoDB is stopped. Its data is kept in the Docker volume ${project}_mongodb_data,
and a backup is in $dump. Once the new release works for you, remove the volume:
  docker volume rm ${project}_mongodb_data
TEXT
}
