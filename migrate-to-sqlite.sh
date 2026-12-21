#!/usr/bin/env bash
# Older bundles re-exec this path immediately after pulling the new release.
set -eu
exec bash "$(dirname "$0")/scripts/migrate-to-sqlite.sh" "$@"
