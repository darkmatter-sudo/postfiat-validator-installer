#!/usr/bin/env bash
# Run cargo for a postfiatl1v2 checkout in a throwaway rust:1.95.0-bookworm
# container: --rm, --network none, --cpus 2, --memory 4g (no extra swap), debuginfo 0,
# nice 15, 2 build jobs; registry and toolchain come from caches under ~/.cache.
# Usage: l1v2-cargo.sh <checkout-dir> <target-cache-name> <command...>
set -euo pipefail
src=$(cd "$1" && pwd); tgt="$HOME/.cache/$2"; shift 2
mkdir -p "$tgt"
exec docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g \
  --user "$(id -u):$(id -g)" \
  -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e CARGO_TARGET_DIR=/target -e CARGO_NET_OFFLINE=true \
  -e CARGO_BUILD_JOBS=2 -e CARGO_INCREMENTAL=0 -e CARGO_PROFILE_DEV_DEBUG=0 -e CARGO_PROFILE_TEST_DEBUG=0 -e PATH=/usr/local/cargo/bin:/usr/bin:/bin \
  -v "$HOME/.cache/l1v2-rustup:/rustup" -v "$HOME/.cache/l1v2-cargo:/cargo" \
  -v "$tgt:/target" -v "$src:/src" -w /src \
  rust:1.95.0-bookworm nice -n 15 "$@"
