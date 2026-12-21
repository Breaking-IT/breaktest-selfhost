#!/usr/bin/env bash
# Run from the Docker host. Use the existing container's exact image and storage.
set -euo pipefail
umask 077

usage() {
    cat <<'HELP'
Usage: ./scripts/compact-results.sh [--dry-run | --apply] [--container NAME] [--backup-dir DIR]

Default: list sealed runs without writing. Default container: breaktest-breaktest-db-1.
For --apply, stop all writers and the DB first. A full offline DB archive is
written under ./backups (or DIR) before compaction. Missing monitoring sweep
locks are created before backup. Restart the stack manually.
HELP
}
die() { echo "Error: $*" >&2; exit 1; }

container=breaktest-breaktest-db-1
backup_dir=./backups
mode=
while (( $# )); do
    case "$1" in
        --apply|--dry-run) [[ -z $mode ]] || die "Choose one mode"; mode=$1; shift ;;
        --container) container=${2:?Missing container name}; shift 2 ;;
        --backup-dir) backup_dir=${2:?Missing backup directory}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done
mode=${mode:---dry-run}
cid=$(docker container inspect --format '{{.Id}}' -- "$container")
image=$(docker container inspect --format '{{.Image}}' "$cid")
source_path=$(docker container inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$cid")
[[ -n $source_path && $source_path != / ]] || die "Expected a dedicated /data mount on $container"
echo "Container: $container   Storage: $source_path"

check_offline() {
    local state running mounts mounted writable
    state=$(docker container inspect --format '{{.State.Status}}' "$cid")
    [[ $state == exited || $state == created ]] || die "Stop $container and all writers before --apply"
    writable=$(docker container inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.RW}}{{end}}{{end}}' "$cid")
    [[ $writable == true ]] || die "The database mount is read-only"
    running=$(docker ps -q --no-trunc)
    if [[ -n $running ]]; then
        # Container IDs are whitespace-separated hex strings.
        # shellcheck disable=SC2086
        mounts=$(docker container inspect --format '{{range .Mounts}}{{println .Source}}{{end}}' $running)
        while IFS= read -r mounted; do
            [[ -n $mounted ]] || continue
            if [[ "$mounted/" == "$source_path/"* || "$source_path/" == "$mounted/"* ]]; then
                die "Another running container mounts $mounted overlapping $source_path"
            fi
        done <<<"$mounts"
    fi
}

helper=(docker run --rm --network none --log-driver none --name "bt-compact-${cid:0:12}")
access=ro
user=1000:1000
if [[ $mode == --apply ]]; then
    check_offline
    # Check the resolved parent before creating anything under a bind mount.
    if [[ -d $source_path ]]; then
        parent=$backup_dir
        while [[ ! -d $parent ]]; do parent=$(dirname -- "$parent"); done
        [[ "$(cd -- "$parent" && pwd -P)/" != "$source_path/"* ]] || die "Choose a backup directory outside /data"
    fi
    mkdir -p -- "$backup_dir"
    backup_dir=$(cd -- "$backup_dir" && pwd -P)
    [[ "$backup_dir/" != "$source_path/"* ]] || die "Choose a backup directory outside /data"
    access=rw
    user=0:0
fi

# Online archives omit sweep locks, but DB 0.3.0 opens one for every catalog
# during backup. Restored tenant directories may still belong to root.
"${helper[@]}" -i --volumes-from "$cid:$access" --user "$user" \
    --entrypoint /bin/bash "$image" -s -- "$mode" <<'SWEEP'
set -euo pipefail
export LC_ALL=C
shopt -s nullglob dotglob
unsafe() { echo "Unsafe monitoring path: $1" >&2; exit 1; }
root=/data/.monitoring
[[ ! -L $root ]] || unsafe "$root"
[[ -e $root ]] || exit 0
[[ -d $root && -r $root && -x $root ]] || unsafe "$root"
for tenant in "$root"/*; do
    [[ ! -L $tenant ]] || unsafe "$tenant"
    [[ -d $tenant ]] || continue
    [[ -x $tenant && ! -L $tenant/native.json ]] || unsafe "$tenant"
    [[ -f $tenant/native.json ]] || continue
    [[ ${tenant##*/} =~ ^[0-9a-f]{24}$ ]] || unsafe "$tenant"
    lock=$tenant/.sweep.lock
    [[ ! -L $lock ]] || unsafe "$lock"
    if [[ -e $lock ]]; then
        [[ -f $lock && $(stat -c '%h:%s' "$lock") == 1:0 ]] || unsafe "$lock"
    elif [[ $1 == --apply ]]; then
        (umask 022; set -C; : > "$lock")
        chown -h 1000:1000 "$lock"
        echo "Created $lock"
    else
        echo "Would create $lock"
    fi
done
SWEEP

if [[ $mode == --apply ]]; then
    archive=$(mktemp -d "$backup_dir/bt-before-compact.XXXXXXXX")/breaktest_db_data.tar
    echo "Backing up to $archive"
    "${helper[@]}" --volumes-from "$cid:ro" --user 0:0 --entrypoint breaktest-db \
        "$image" backup /data --offline-include-host-metrics > "$archive.partial"
    [[ -s $archive.partial ]] || die "Empty DB backup"
    tar -tf "$archive.partial" >/dev/null
    mv "$archive.partial" "$archive"
    echo "Backup complete."
    check_offline
fi

"${helper[@]}" -i --volumes-from "$cid:$access" --user "$user" \
    --entrypoint /bin/bash "$image" -s -- "$mode" <<'WORKER'
set -euo pipefail
export LC_ALL=C
mode=$1
breaktest-db --version
[[ -r /data && -x /data ]] || { echo "Cannot list /data" >&2; exit 1; }
[[ $(breaktest-db --help) == *"compact ROOT RUN_ID"* ]] || { echo "Missing DB compact command" >&2; exit 1; }
as_owner=(setpriv --reuid=1000 --regid=1000 --clear-groups)
if [[ $mode == --apply ]]; then
    "${as_owner[@]}" test -w /data || { echo "UID 1000 cannot write /data" >&2; exit 1; }
fi

# Legacy imports can leave empty root-owned publication locks. Never follow
# links, change payload ownership, delete locks or run compact as root.
check_lock() {
    local path=$1
    if [[ -L $path || ( -e $path && ! -f $path ) ]]; then
        echo "Unsafe lock: $path" >&2
        return 1
    fi
    [[ -e $path ]] || return 0
    local attrs
    attrs=$(stat -c '%u:%h:%s' "$path") || return 1
    if [[ $attrs == 0:1:0 ]]; then
        if [[ $mode == --apply ]]; then
            chown -h --from=0 1000:1000 "$path" || return 1
            echo "Repaired $path"
        else
            echo "Would repair $path"
        fi
    elif [[ $attrs != 1000:1:0 ]]; then
        echo "Unexpected lock ownership, link count or size: $path ($attrs)" >&2
        return 1
    fi
}

compact_run() {
    local id=$1 result before after
    result=$("${as_owner[@]}" breaktest-db compact /data "$id") || return 1
    echo "$result"
    [[ $result =~ \"before_bytes\":([0-9]+) ]] || return 1
    before=${BASH_REMATCH[1]}
    [[ $result =~ \"after_bytes\":([0-9]+) ]] || return 1
    after=${BASH_REMATCH[1]}
    if (( before > after )); then
        changed=$((changed + 1))
        saved=$((saved + before - after))
    else
        unchanged=$((unchanged + 1))
    fi
}

sealed=0 changed=0 unchanged=0 failed=0 saved=0
shopt -s nullglob
for dir in /data/*; do
    id=${dir##*/}
    [[ $id =~ ^[A-Za-z0-9_-]{1,64}$ && -d $dir && ! -L $dir ]] || continue
    bundle=$dir
    if [[ ! -f $bundle/bundle.json ]]; then
        bundle=$dir/data
        [[ ! -L $bundle && -f $bundle/bundle.json ]] || continue
    fi
    [[ ! -L $bundle/bundle.json ]] || { echo "Unsafe marker: $bundle/bundle.json" >&2; exit 1; }
    if (( sealed == 0 )); then check_lock /data/.trim-maintenance.lock; fi
    sealed=$((sealed + 1))
    echo "[$sealed] $id"
    if ! check_lock "/data/.publish-$id.lock"; then
        failed=$((failed + 1))
        continue
    fi
    [[ $mode == --apply ]] || continue
    if ! compact_run "$id"; then
        echo "Failed to compact $id" >&2
        failed=$((failed + 1))
    fi
done
if [[ $mode == --dry-run ]]; then
    echo "Dry run: $sealed sealed runs, $failed lock errors. No changes made."
else
    echo "Sealed: $sealed  Changed: $changed  Unchanged: $unchanged  Failed: $failed  Checkpoint bytes saved: $saved"
fi
(( failed == 0 ))
WORKER
