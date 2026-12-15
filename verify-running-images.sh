#!/bin/bash
# Read-only post-start check: a rebuilt tag must match each running container.
# A targeted restart passes --services "name ..." before the Compose command.
# A full start checks the entire project.
bt_verify_running_images() {
    local ids id record image actual expected
    local -a services=()
    if [ "${1:-}" = "--services" ]; then
        read -r -a services <<< "$2"
        shift 2
    fi
    if [ "${#services[@]}" -gt 0 ]; then
        ids=$("$@" ps -q "${services[@]}") || return 1
    else
        ids=$("$@" ps -q) || return 1
    fi
    if [ "${#services[@]}" -gt 0 ] && [ -z "$ids" ]; then
        echo "Error: no running containers found for ${services[*]}" >&2
        return 1
    fi
    for id in $ids; do
        record=$(docker inspect --format '{{.Config.Image}} {{.Image}}' "$id") || return 1
        image=${record% *}
        actual=${record##* }
        expected=$(docker image inspect --format '{{.Id}}' "$image") || return 1
        if [ "$actual" != "$expected" ]; then
            echo "Error: $id is running $actual, but $image resolves to $expected. Recreate this service before testing." >&2
            return 1
        fi
        echo "Verified running image: $image ($actual)"
    done
}
