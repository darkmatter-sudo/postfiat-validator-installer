#!/usr/bin/env bash
# Run cargo for the review harness crate (harness/) against a postfiatl1v2 checkout,
# in the same throwaway rust:1.95.0-bookworm container settings as l1v2-cargo.sh:
# checkout mounted read-only at /src, harness at /h, caches under ~/.cache.
# Usage: harness-cargo.sh <l1v2-checkout> <harness-dir> <target-cache-name> <cargo args...>
set -euo pipefail
src=$(cd "$1" && pwd); h=$(cd "$2" && pwd); tgt="$HOME/.cache/$3"; shift 3
mkdir -p "$tgt"
exec docker run --rm --cpus 2 --memory "${L1V2_MEM:-4g}" --memory-swap "${L1V2_MEM:-4g}" \
  --user "$(id -u):$(id -g)" \
  -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e CARGO_TARGET_DIR=/target \
  -e CARGO_BUILD_JOBS=2 -e CARGO_INCREMENTAL=0 -e PATH=/usr/local/cargo/bin:/usr/bin:/bin \
  -v "$HOME/.cache/l1v2-rustup:/rustup" -v "$HOME/.cache/l1v2-cargo:/cargo" \
  -v "$tgt:/target" -v "$src:/src:ro" -v "$h:/h" -w /h \
  rust:1.95.0-bookworm nice -n 15 cargo "$@"
