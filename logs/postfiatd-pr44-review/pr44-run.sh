#!/usr/bin/env bash
# Run one command in the throwaway pr53-build:24.04 container (builder image reused from the PR #53 review) against the review worktree
# (mounted at /src, the same path the full build configured), resource-capped (4.5 GiB, below
# host RAM minus the live node), no network.
# Never touches the live postfiatd/postfiatd-sentry containers.
# Usage: pr44-run.sh <worktree> <conan-cache-dir> <command...>
set -uo pipefail
WT=${1:?worktree}; CC_DIR=${2:?conan cache}; shift 2
docker run --rm --network none --user "$(id -u):$(id -g)" \
  --memory=4500m --memory-swap=4500m --cpu-shares=256 --pids-limit=4096 \
  -e HOME=/conan/home -e CONAN_HOME=/conan \
  -v "$WT":/src -v "$CC_DIR":/conan -w /src \
  pr53-build:24.04 "$@"
