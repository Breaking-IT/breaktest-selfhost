#!/usr/bin/env bash
# Called only by upgrade.sh for pre-SQLite installations.
# The last MongoDB release owns its MongoDB version upgrades and the results
# copier. Run its launcher against the original project and bind mounts.
bt_start_results_bridge() (
  local revision=8b2c042b280cac763b3bf0e7170710e5737e5467 bridge
  if ! command -v git >/dev/null || ! command -v tar >/dev/null; then
    echo "Install Git and tar to load the pinned v26.12.3 migration bundle, then retry." >&2
    exit 1
  fi
  bridge=$(mktemp -d ./.breaktest-upgrade.XXXXXXXX)
  trap 'rm -rf "$bridge"' EXIT
  if ! git cat-file -e "$revision^{commit}" 2>/dev/null; then
    git init -q "$bridge"
    if ! git -C "$bridge" fetch --quiet --depth=1 https://github.com/Breaking-IT/breaktest-selfhost.git refs/tags/v26.12.3 ||
       ! git -C "$bridge" cat-file -e "$revision^{commit}" 2>/dev/null; then
      echo "Cannot load v26.12.3. Allow GitHub access or provide commit $revision in the local self-host Git history." >&2
      exit 1
    fi
    git -C "$bridge" archive "$revision" | tar -x -C "$bridge"
  else
    git archive "$revision" | tar -x -C "$bridge"
  fi
  # Only the version pins, helpers and Compose definitions come from the
  # archive. config.env and all relative data paths stay in the installation.
  sed -e "s|version\.env|$bridge/version.env|g" \
      -e "s|docker-compose\.|$bridge/docker-compose.|g" \
      -e 's/COMPOSE_FILES=(-f /COMPOSE_FILES=(--project-directory . -f /' \
      "$bridge/upgrade.sh" > "$bridge/run.sh"
  bash "$bridge/run.sh" --no-bundle-update --project-name "$1"
)

bt_upgrade_legacy() (
  set -a
  source config.env
  set +a
  local project="${PROJECT_NAME:-${BREAKTEST_COMPOSE_PROJECT_NAME:-breaktest}}" mongo worker state
  local args=(--no-bundle-update --project-name "$project")
  if [ "$ASSUME_YES" = true ]; then args+=(--yes); fi
  if [ -z "${MONGO_INITDB_ROOT_PASSWORD:-}" ]; then
    bt_require_embedded_store config.env
    exit 1
  fi
  if ! docker volume inspect "${project}_mongodb_data" >/dev/null; then
    echo "Missing MongoDB volume for $project. Check --project-name before upgrading." >&2
    exit 1
  fi
  bt_configure_timescaledb config.env false
  if bt_timescaledb_enabled; then
    mongo=$(docker ps -q --filter "label=com.docker.compose.project=$project" --filter label=com.docker.compose.service=mongodb)
    state=none
    if [ -n "$mongo" ]; then
      state=$(bt_results_copy_state "$mongo") || {
        echo "Cannot check the results copy in MongoDB. Resolve the MongoDB error above and retry." >&2
        exit 1
      }
    fi
    if [ "$state" != done ]; then
      worker=$(docker ps -q --filter "label=com.docker.compose.project=$project" --filter label=com.docker.compose.service=results-migration)
      if [ -z "$worker" ]; then
        if grep -q '^BREAKTEST_VERSION=..*' config.env; then
          echo "Remove the BREAKTEST_VERSION override before upgrading through v26.12.3." >&2
          exit 1
        fi
        echo "BreakTest v26.12.3 will restart the stack to copy TimescaleDB results to BreakTest DB."
        if [ "$ASSUME_YES" != true ]; then
          if [ ! -t 0 ]; then echo "Run in a terminal or pass --yes." >&2; exit 1; fi
          read -r -p 'Continue? [y/N]: ' answer
          case "$answer" in y|Y|yes|YES) ;; *) exit 1 ;; esac
        fi
        bt_start_results_bridge "$project"
      fi
      echo "Upgrade pending (results copy: ${state:-unknown}). Check Customers and the results-migration container logs." >&2
      echo "Run ./upgrade.sh --project-name $project again once the copy is complete. MongoDB is still in use." >&2
      exit 1
    fi
  fi
  exec bash ./migrate-to-sqlite.sh "${args[@]}"
)
