#!/usr/bin/env bash
# Host wrapper: build the throwaway image and run build.sh against a worktree in a
# resource-capped container. Never touches the live postfiatd/postfiatd-sentry containers.
# Usage: run-build.sh <worktree> <conan-cache-dir> [jobs]
set -uo pipefail
WT=${1:?worktree}; CC_DIR=${2:?conan cache}; JOBS=${3:-3}
HERE=$(cd "$(dirname "$0")" && pwd)
IMG=pr53-build:24.04  # builder image reused from the PR #53 review (identical Dockerfile layers)
# MEM: container cap. 4.5g keeps cap + live postfiatd limit (2.25g) + monitoring under host RAM,
# so an oversized compile is killed by the container cgroup, never by a host-wide OOM.
MEM=${MEM:-4500m}
echo "== $(date -u +%FT%TZ) run-build start host_nproc=$(nproc) host_mem_kib=$(awk '/MemTotal/{print $2}' /proc/meminfo)"
echo "worktree_head=$(git -C "$WT" rev-parse HEAD)"
docker build -q -t "$IMG" -f "$HERE/Dockerfile" "$HERE" || exit 10
docker image inspect "$IMG" --format 'image_id={{.Id}}'
docker run --rm --name pr44-build --user "$(id -u):$(id -g)" \
  --memory="$MEM" --memory-swap="$MEM" --cpu-shares=256 --pids-limit=4096 \
  -e HOME=/conan/home -e CONAN_HOME=/conan -e JOBS="$JOBS" -e MAKE_OVERRIDE="${MAKE_OVERRIDE:-}" -e EXTRA_LDFLAGS="${EXTRA_LDFLAGS:-}" -e EXTRA_CXXFLAGS="${EXTRA_CXXFLAGS:-}" \
  -v "$WT":/src -v "$CC_DIR":/conan -v "$HERE/build.sh":/build.sh:ro \
  "$IMG" bash /build.sh
rc=$?
echo "== $(date -u +%FT%TZ) run-build end rc=$rc"
exit $rc
