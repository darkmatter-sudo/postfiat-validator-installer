#!/usr/bin/env bash
# Run cargo for a postfiatl1v2 checkout in a throwaway rust:1.95.0-bookworm container:
# --rm, --cpus 2, --memory 4g, debuginfo 0, nice 15, 1 build job (2 jobs OOM the 4 GB container on the
# postfiat-node lib test target), caches under ~/.cache, 3 h cap.
# PF_NET=none runs it with --network none and CARGO_NET_OFFLINE=true (everything after the fetch).
# Usage: pr695-cargo.sh <checkout-dir> <target-cache-name> <cargo args...>
set -euo pipefail
src=$(cd "$1" && pwd); tgt="$HOME/.cache/$2"; shift 2
mkdir -p "$tgt"
exec docker run --rm --network "${PF_NET:-bridge}" --cpus 2 --memory 4g --memory-swap 4g \
  --user "$(id -u):$(id -g)" -e HOME=/tmp -e CARGO_NET_OFFLINE="$([ "${PF_NET:-bridge}" = none ] && echo true || echo false)" \
  -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e CARGO_TARGET_DIR=/target \
  -e CARGO_BUILD_JOBS=1 -e CARGO_INCREMENTAL=0 -e CARGO_PROFILE_DEV_DEBUG=0 -e CARGO_PROFILE_TEST_DEBUG=0 -e PATH=/usr/local/cargo/bin:/usr/bin:/bin \
  -v "$HOME/.cache/l1v2-rustup:/rustup" -v "$HOME/.cache/l1v2-cargo:/cargo" \
  -v "$tgt:/target" -v "$src:/src" -w /src \
  rust:1.95.0-bookworm timeout -k 30 10800 nice -n 15 cargo "$@"
