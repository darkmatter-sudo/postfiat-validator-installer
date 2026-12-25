#!/usr/bin/env bash
# Runs inside the throwaway rust:1.95.0-bookworm container started by review-run.sh, as the calling user.
# Usage: inner.sh SCRATCH PHASE [ARG]
#   fetch TREE     cargo fetch --locked (the only phase run with network; all others run with --network none and
#                  CARGO_NET_OFFLINE=true)
#   tests TREE     rpc_sdk root_accounts tests + wallet_wasm lib tests, both with feature new-devnet-accounts (without
#                  it wallet_wasm leaves out root_account_signing.rs, the file the PR edits), in SCRATCH/TREE
#   wasmrev        the review-only wallet_wasm test (edge_wasm.rs) on a copy of the head file, then restore
#   mut ID         apply mutant ID (mutants.py) to SCRATCH/mut (a copy of head), build, run the PR tests (the 5
#                  recovery_phrase:: tests for D/R/P, the wallet_wasm lib tests for W) and the
#                  review checks (vectors.py over restored backups, edge.py, or the review-only wasm test); restore
# Every cargo run is --locked; each tree has its own CARGO_TARGET_DIR (SCRATCH/target-TREE).
set -uo pipefail
SCR=$1 PHASE=$2 ARG=${3:-} B=/b
export HOME=$SCR/home CARGO_HOME=$SCR/cargo RUSTUP_HOME=$SCR/rustup
export CARGO_BUILD_JOBS=2 CARGO_INCREMENTAL=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_PROFILE_DEV_DEBUG=0
export PATH=$CARGO_HOME/bin:$PATH
mkdir -p "$HOME"
[ -d "$CARGO_HOME/bin" ] || cp -a /usr/local/cargo/. "$CARGO_HOME/"
[ -d "$RUSTUP_HOME/toolchains" ] || cp -a /usr/local/rustup/. "$RUSTUP_HOME/"
VEC=docs/fixtures/wallets/recovery-phrase-vectors-v1.json
WT=crates/wallet_wasm/src/root_account_signing.rs
# Drops progress lines; `|| true` because a fully filtered output (cargo fetch) makes grep exit 1 under pipefail.
quiet() { grep -vE '^\s*(Compiling|Downloaded|Downloading|Updating|Locking|Adding|Fresh|Blocking|Running) |^info: (syncing|latest|downloading|installing)' || true; }
rpc_tests() { # <tree> [filter]: the whole root_accounts test binary, or only the tests matching filter
  (cd "$SCR/$1" && CARGO_TARGET_DIR=$SCR/target-$1 cargo test --locked -p postfiat-rpc-sdk --features new-devnet-accounts \
    --test root_accounts -- "${2:-}" 2>&1 | quiet)
}
wasm_tests() { # <tree>
  (cd "$SCR/$1" && CARGO_TARGET_DIR=$SCR/target-$1 cargo test --locked -p postfiat-wallet-wasm --features new-devnet-accounts --lib 2>&1 | quiet)
}
insert_wasm_test() { # <tree>: append edge_wasm.rs after the PR's option_d test in a copy of the file
  cp "$SCR/$1/$WT" "$SCR/wasm-file.orig"
  python3 -I - "$SCR/$1/$WT" "$B/edge_wasm.rs" <<'PY' || return 3
import sys
path, edge = sys.argv[1], open(sys.argv[2]).read()
text = open(path).read()
anchor = "#[test]\nfn option_d_enforces_mnemonic_entropy_and_separates_roles() {"
assert text.count(anchor) == 1, "wasm anchor not found exactly once"
open(path, "w").write(text.replace(anchor, edge + anchor))
print("review wasm test inserted before line", text[: text.index(anchor)].count("\n") + 1)
PY
}
restore_backups() { # <tree> <dir>: restore-phrase every vector case with the tree's binary into <dir>
  local bin=$SCR/target-$1/debug/postfiat-root-account d=$2
  mkdir -p "$d"
  python3 -I - "$SCR/$1/$VEC" "$bin" "$d" <<'PY'
import json, os, subprocess, sys
vec, binary, d = sys.argv[1:]
for i, c in enumerate(json.load(open(vec, encoding="utf-8"))["cases"]):
    w, p = os.path.join(d, "words-%d" % i), os.path.join(d, "pass-%d" % i)
    open(w, "w", encoding="utf-8").write(c["phrase"])
    args = [binary, "restore-phrase", c["chain_id"], c["genesis_hash"], str(c["protocol_version"]), w,
            os.path.join(d, "root-%d.json" % i), os.path.join(d, "day-%d.json" % i),
            "--account-index", str(c["account_index"])]
    if c["passphrase"]:
        open(p, "w", encoding="utf-8").write(c["passphrase"] + "\n")
        args += ["--passphrase-file", p]
    r = subprocess.run(args, capture_output=True, text=True)
    print("RESTORE case=%d rc=%d address=%s" % (i, r.returncode, r.stdout.strip()))
PY
}

[ "$PHASE" = fetch ] || export CARGO_NET_OFFLINE=true
case $PHASE in
  fetch)
    (cd "$SCR/$ARG" && cargo fetch --locked 2>&1 | quiet | tail -3); echo "STEP fetch tree=$ARG rc=${PIPESTATUS[0]}"
    ;;
  tests)
    echo "inner tests $ARG: $(cd "$SCR/$ARG" && rustc --version), $(cd "$SCR/$ARG" && cargo --version)"
    echo "== cargo test --locked -p postfiat-rpc-sdk --features new-devnet-accounts --test root_accounts ($ARG)"
    rpc_tests "$ARG"; echo "STEP rpc tree=$ARG rc=${PIPESTATUS[0]}"
    echo "== cargo test --locked -p postfiat-wallet-wasm --features new-devnet-accounts --lib ($ARG)"
    wasm_tests "$ARG"; echo "STEP wasm tree=$ARG rc=${PIPESTATUS[0]}"
    ;;
  wasmrev)
    insert_wasm_test head || exit 3
    (cd "$SCR/head" && REVIEW_EXPECTED=$SCR/expected-wasm.txt CARGO_TARGET_DIR=$SCR/target-head cargo test --locked \
      -p postfiat-wallet-wasm --features new-devnet-accounts --lib -- review_pr891_wasm_inputs_match_the_independent_recompute --nocapture 2>&1 | quiet)
    echo "STEP wasmrev rc=${PIPESTATUS[0]}"
    cp "$SCR/wasm-file.orig" "$SCR/head/$WT"
    echo "STEP restored dirty=$(git -C "$SCR/head" status --porcelain | wc -l)"
    ;;
  mut)
    M=$SCR/mut
    python3 -I "$B/mutants.py" apply "$M" "$ARG"; rc=$?
    echo "STEP apply rc=$rc"
    [ "$rc" -eq 0 ] || exit 3
    case $ARG in
      W*)
        wasm_tests mut; echo "STEP pr-wasm-tests id=$ARG rc=${PIPESTATUS[0]}"
        insert_wasm_test mut || exit 3
        (cd "$M" && REVIEW_EXPECTED=$SCR/expected-wasm.txt CARGO_TARGET_DIR=$SCR/target-mut cargo test --locked \
          -p postfiat-wallet-wasm --features new-devnet-accounts --lib -- review_pr891_wasm_inputs_match_the_independent_recompute 2>&1 | quiet \
          | grep -E 'REVIEW_WASM|panicked|assertion|left:|right:|test result')
        echo "STEP review-wasm id=$ARG rc=${PIPESTATUS[0]}"
        ;;
      *)
        rpc_tests mut recovery_phrase:: | grep -E '^test |test result|panicked|^---- '; echo "STEP pr-rpc-tests id=$ARG rc=${PIPESTATUS[0]}"
        rm -rf "$SCR/mut-backups"
        restore_backups mut "$SCR/mut-backups"
        python3 -I "$B/vectors.py" "$M/$VEC" "$SCR/english.txt" "$SCR/mut-backups" | grep -E 'match=FAIL|VECTORS'
        echo "STEP review-vectors id=$ARG rc=${PIPESTATUS[0]}"
        (cd "$SCR/edge-tmp" && TMPDIR=$SCR/edge-tmp python3 -I "$B/edge.py" "$SCR/target-mut/debug/postfiat-root-account" \
          "$M/$VEC" "$SCR/english.txt" | grep -E '^EDGE .* FAIL |^EDGE rows')
        echo "STEP review-edge id=$ARG rc=${PIPESTATUS[0]}"
        ;;
    esac
    git -C "$M" checkout -q -- . && echo "STEP restored dirty=$(git -C "$M" status --porcelain | wc -l)"
    ;;
  *) echo "unknown phase $PHASE" >&2; exit 2 ;;
esac
