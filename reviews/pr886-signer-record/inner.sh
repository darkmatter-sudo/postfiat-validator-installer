#!/usr/bin/env bash
# Runs inside the throwaway rust:1.95.0-bookworm container started by review-run.sh, as the calling user.
# Usage: inner.sh SCRATCH PHASE [ARG]
#   rust            both named PR tests at head (+ the review-only edge test), cargo --locked
#   rustmut NAME    apply Rust mutant NAME (mutants.py) to the head tree, run the named test, restore the tree
#   lean            pinned Lean 4.20.0 (tarball unpacked here) + lean4checker built from the pinned tarball
#   check TREE      scripts/check-lean-formal-proofs in SCRATCH/TREE (head, base or merge)
#   axioms          #print axioms for the theorems the PR adds, in the head package
#   leanmut NAME    copy the built head package, apply Lean mutant NAME, lake build --wfail
set -uo pipefail
SCR=$1 PHASE=$2 ARG=${3:-} B=/b
export HOME=$SCR/home CARGO_HOME=$SCR/cargo RUSTUP_HOME=$SCR/rustup CARGO_TARGET_DIR=$SCR/target
export CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_PROFILE_DEV_DEBUG=0
export PATH=$SCR/lean/lean-4.20.0-linux/bin:$CARGO_HOME/bin:$PATH LEAN4CHECKER=$SCR/l4c/.lake/build/bin/lean4checker
mkdir -p "$HOME"
[ -d "$CARGO_HOME/bin" ] || cp -a /usr/local/cargo/. "$CARGO_HOME/"
[ -d "$RUSTUP_HOME/toolchains" ] || cp -a /usr/local/rustup/. "$RUSTUP_HOME/"
H=$SCR/head
PKG=formal/lean/fastpay-v3
NODE_TEST=input_entries_must_outlive_the_recovery_window
EXEC_TEST=a_second_certificate_after_the_close_voids_a_payable_first_one
EDGE_TEST=review_pr886_kept_inputs_still_lose_the_lock_entries
quiet() { grep -vE '^\s*(Compiling|Downloaded|Downloading|Updating|Locking|Adding|Fresh|Blocking) |^info: (syncing|latest|downloading|installing)'; }
node_test() { # <filter>
  (cd "$H" && cargo test --locked -p postfiat-node --lib -- "$1" 2>&1 | quiet)
}
exec_test() {
  (cd "$H" && cargo test --locked -p postfiat-execution --lib -- "$EXEC_TEST" 2>&1 | quiet)
}

case $PHASE in
  rust)
    echo "inner rust: $(cd "$H" && rustc --version), $(cd "$H" && cargo --version)"
    echo "== cargo test --locked -p postfiat-node --lib -- $NODE_TEST"
    node_test "$NODE_TEST"; echo "STEP node rc=${PIPESTATUS[0]}"
    echo "== cargo test --locked -p postfiat-execution --lib -- $EXEC_TEST"
    exec_test; echo "STEP exec rc=${PIPESTATUS[0]}"
    echo "== review-only edge test appended to a copy of tests.rs: $EDGE_TEST"
    T=crates/node/src/validator_signer_guard/tests.rs
    cp "$H/$T" "$SCR/tests.rs.orig"
    python3 -I - "$H/$T" "$B/edge_pr886.rs" <<'PY' || exit 3
import sys
path, edge = sys.argv[1], open(sys.argv[2]).read()
text = open(path).read()
anchor = "    #[test]\n    fn root_profile_signer_guard_allows_up_to_64_inputs_and_refuses_65() {"
assert text.count(anchor) == 1, "edge anchor not found exactly once"
open(path, "w").write(text.replace(anchor, edge + anchor))
print("edge test inserted before line", text[: text.index(anchor)].count("\n") + 1)
PY
    (cd "$H" && cargo test --locked -p postfiat-node --lib -- "$EDGE_TEST" --nocapture 2>&1 | quiet)
    echo "STEP edge rc=${PIPESTATUS[0]}"
    cp "$SCR/tests.rs.orig" "$H/$T"
    git -C "$H" status --porcelain | sed 's/^/dirty /'
    echo "STEP restored rc=$(git -C "$H" status --porcelain | wc -l)"
    ;;
  rustmut)
    python3 -I "$B/mutants.py" apply "$H" "$ARG"; rc=$?
    echo "STEP apply rc=$rc"
    [ "$rc" -eq 0 ] || exit 3
    case $ARG in
      R4-*) exec_test; echo "STEP test rc=${PIPESTATUS[0]}" ;;
      *) node_test "$NODE_TEST"; echo "STEP test rc=${PIPESTATUS[0]}" ;;
    esac
    git -C "$H" checkout -q -- crates
    echo "STEP restored rc=$(git -C "$H" status --porcelain | wc -l)"
    ;;
  lean)
    mkdir -p "$SCR/lean"
    tar -xf "$SCR/lean-4.20.0-linux.tar" -C "$SCR/lean" || exit 3
    lean --version
    tb=$(awk '{print $2}' "$H/formal/lean/lean4checker.sha256"); c=${tb#lean4checker-}; c=${c%.tar.gz}
    echo "lean4checker tarball $tb (commit $c)"
    curl -fsSL --retry 3 -o "$SCR/$tb" "https://github.com/leanprover/lean4checker/archive/$c.tar.gz" || exit 3
    (cd "$SCR" && sha256sum -c "$H/formal/lean/lean4checker.sha256") || exit 3
    mkdir -p "$SCR/l4c" && tar -xzf "$SCR/$tb" -C "$SCR/l4c" --strip-components=1
    (cd "$SCR/l4c" && lake build lean4checker 2>&1 | tail -2)
    echo "STEP lean4checker rc=$([ -x "$LEAN4CHECKER" ] && echo 0 || echo 1)"
    ;;
  check)
    echo "== $ARG: python3 scripts/check-lean-formal-proofs   (lean $(lean --version | grep -oE 'version [0-9.]+'))"
    (cd "$SCR/$ARG" && python3 -I scripts/check-lean-formal-proofs 2>&1)
    echo "STEP check-$ARG rc=$?"
    ;;
  axioms)
    cd "$H/$PKG" || exit 3
    {
      echo "import FastPayV3"
      for t in close_pruning_signs_again close_pruning_two_certificates close_pruning_breaks_single_lock \
               SignerRecord.Sound.act SignerRecord.after_sound order_eq_of_lock tombstones_give_both_locks \
               dropping_retired_keeps_live_claims; do
        echo "#print axioms FastPayV3.$t"
      done
    } > "$SCR/Axioms886.lean"
    cat "$SCR/Axioms886.lean"
    lake env lean "$SCR/Axioms886.lean" 2>&1
    echo "STEP axioms rc=$?"
    ;;
  leanmut)
    M=$SCR/leanmut/$ARG
    rm -rf "$M" && mkdir -p "$M/$PKG" && cp -a "$H/$PKG/." "$M/$PKG/" || exit 3
    python3 -I "$B/mutants.py" apply "$M" "$ARG"; rc=$?
    echo "STEP apply rc=$rc"
    [ "$rc" -eq 0 ] || exit 3
    (cd "$M/$PKG" && lake build --wfail > "$SCR/leanmut-$ARG.out" 2>&1); rc=$?
    # each error with the declaration it falls in (nearest theorem/def at or above the line)
    python3 -I - "$SCR/leanmut-$ARG.out" "$M/$PKG/FastPayV3/SignerRecord.lean" <<'PY'
import re, sys
out, src = open(sys.argv[1]).read(), open(sys.argv[2]).read().splitlines()
seen = 0
for m in re.finditer(r"error: [^\n]*?SignerRecord\.lean:(\d+):(\d+): ([^\n]*)", out):
    line = int(m.group(1))
    decl = next((re.match(r"(?:theorem|def|structure) (\S+)", src[i]).group(1) for i in range(line - 1, -1, -1)
                 if re.match(r"(?:theorem|def|structure) \S+", src[i])), "?")
    print(f"ERROR SignerRecord.lean:{line} in {decl}: {m.group(3)[:120]}")
    seen += 1
print(f"errors in SignerRecord.lean: {seen}")
PY
    echo "STEP build rc=$rc"
    rm -rf "$M"
    ;;
  *) echo "unknown phase $PHASE"; exit 2 ;;
esac
