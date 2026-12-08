#!/usr/bin/env bash
# Capture a test fixture from a live host, read-only: three GETs on the Docker socket + `stat -f` of DockerRootDir,
# reduced with jq to the fields pft_dockerdisk.py reads (no env, labels, IPs or command lines are kept).
# Usage: tests/capture-fixture.sh NAME CONTAINER [ssh-target]   -> tests/fixtures/NAME/{df,info,inspect}.json + statvfs
# Run it from the repo folder dockerdisk/; the docker socket must be readable by the (local or remote) user.
set -euo pipefail
name="${1:?NAME}"; ctr="${2:?CONTAINER}"; target="${3:-}"
[[ "$name" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { echo "bad NAME" >&2; exit 3; }
[[ "$ctr" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$ ]] || { echo "bad CONTAINER" >&2; exit 3; }
out="$(dirname "$0")/fixtures/$name"; mkdir -p "$out"
# shellcheck disable=SC2029 # the command is built here on purpose (fixed strings + validated NAME/CONTAINER)
run() { if [ -n "$target" ]; then ssh "$target" "$1" </dev/null; else bash -c "$1"; fi; }
get() { run "curl -sf --max-time 60 --unix-socket /var/run/docker.sock 'http://d$1'"; }
get /system/df | jq '{LayersSize,
  Images: [.Images[] | {Id, RepoTags, Size, SharedSize, Containers}],
  Containers: [.Containers[] | {Id, Names, State, SizeRw, ImageID}],
  Volumes: [.Volumes[] | {Name, UsageData}],
  BuildCache: [(.BuildCache // [])[] | {ID, Type, Size, InUse, Shared}]}' > "$out/df.json"
get /info | jq '{DockerRootDir}' > "$out/info.json"
get "/containers/$ctr/json" | jq '{Name, Mounts: [.Mounts[] | {Type, Name, Destination}]}' > "$out/inspect.json"
root="$(jq -r .DockerRootDir "$out/info.json")"
# statvfs as SIZE:AVAIL bytes (f_blocks*f_frsize : f_bavail*f_frsize), the same numbers os.statvfs gives
run "stat -f -c '%b %a %S' '$root'" | awk '{printf "%d:%d\n", $1 * $3, $2 * $3}' > "$out/statvfs"
echo "captured $out: $(jq '.Images|length' "$out/df.json") images, $(jq '.Containers|length' "$out/df.json") containers, $(jq '.Volumes|length' "$out/df.json") volumes, statvfs $(cat "$out/statvfs")"
