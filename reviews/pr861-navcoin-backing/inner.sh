#!/usr/bin/env bash
# Runs inside the throwaway rust:1.95.0-bookworm container started by review-run.sh, as the calling user.
# Usage: inner.sh SCRATCH TREE PHASE [ARG...]      (TREE = head or merge, a checkout under SCRATCH)
#   tools          rustup toolchain nightly-2026-11-25 (Charon's compiler), lean/lake versions
#   cache          lake exe cache get (prebuilt Mathlib) in the package
#   build          lake build --wfail (all proofs + #print axioms)
#   regen          ./regenerate.sh: source.sha256 -c, Charon/Aeneas translation, diff against the committed files
#   copies ID...   review_mutants.py run: the PR's altered copies 0-9 and this review's mutants M1-M6
#   probe          review_mutants.py probe: rustc 1.95.0 on the cut-out Rust (mutant probes, boundary cases)
# Lean comes from the release tarball review-run.sh checked and unpacked under SCRATCH; Aeneas (with Charon) is
# downloaded and SHA-256-checked by the PR's own translate.sh into SCRATCH/aeneas-tools.
set -uo pipefail
SCR=$1 TREE=$2 PHASE=$3
shift 3
export HOME=$SCR/home CARGO_HOME=$SCR/cargo RUSTUP_HOME=$SCR/rustup AENEAS_TOOLS=$SCR/aeneas-tools
export CARGO_BUILD_JOBS=2 CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=0 NO_COLOR=1 TERM=dumb
export PATH=$SCR/lean-4.36.0-linux/bin:$CARGO_HOME/bin:$PATH
# One Cargo target dir per tree: cargo leaves the path out of the metadata hash of path packages, so a target dir
# shared by head and merge reused the head's postfiat_types for the merge (dev run 01, regenerate failed on main).
export CARGO_TARGET_DIR=$SCR/target-$TREE
mkdir -p "$HOME"
[ -d "$CARGO_HOME/bin" ] || cp -a /usr/local/cargo/. "$CARGO_HOME/"
[ -d "$RUSTUP_HOME/toolchains" ] || cp -a /usr/local/rustup/. "$RUSTUP_HOME/"
D=$SCR/$TREE/formal/lean-extraction/market-policy
cd "$D" || exit 2
# Lake prints per-job progress lines; keep messages, errors and the summary only.
quiet() { sed -E 's/\x1b\[[0-9;?]*[A-Za-z]//g' | grep -vE '^\s*$|^(Applied prepasses|Translated |Post-processed )' | grep -vE '^(\s*Compiling|\s*Downloaded|\s*Downloading|\s*Updating|\s*Locking|\s*Adding|info: (syncing|latest|downloading|installing)|. \[[0-9]+/[0-9]+\] (Built|Replayed|Fetched|Running|Building|Checking))'; }
s() { # <name> <cmd...>: echo, run, record rc
  local n=$1; shift
  echo "\$ $*"
  "$@" 2>&1 | quiet
  local rc=${PIPESTATUS[0]}
  echo "STEP $n rc=$rc"
  return "$rc"
}
case $PHASE in
  tools)
    s rustup rustup toolchain install nightly-2026-11-25 --profile minimal -c rustc-dev,llvm-tools,rust-src
    s leanver lean --version
    s lakever lake --version
    echo "lean-toolchain: $(cat lean-toolchain)" ;;
  cache) s cache lake exe cache get ;;
  build) s build lake build --wfail ;;
  regen) s regen ./regenerate.sh ;;
  copies) s "copies-$*" python3 -u /b/review_mutants.py "$D" run "$@" ;;
  probe) s probe python3 -u /b/review_mutants.py "$D" probe ;;
  *) echo "unknown phase $PHASE" >&2; exit 2 ;;
esac
