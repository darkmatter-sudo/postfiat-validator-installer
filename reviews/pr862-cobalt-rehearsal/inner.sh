#!/usr/bin/env bash
# Runs inside a throwaway rust:1.95.0-bookworm container started by review-run.sh, as the calling user.
# Follows the reproduction recipe in scripts/cobalt-authority-loopback (head 9fb62a61) step by step; the only
# changes: CARGO_BUILD_JOBS=1 (memory cap), cargo fetch in a separate networked phase (the recipe assumes a
# populated offline cache), and python3 instead of jq (the image has no jq).
# Usage: inner.sh SCRATCH PHASE
#   fetch       cargo fetch --locked for the base and candidate trees (the only phase with network)
#   base        recipe L16-19: baseline bin + validator_profile_network example, fixture --keyed-testnet
#   cand-lib    recipe L20-22: candidate lib test executable (--no-run, JSON), its path into SCRATCH/libtest.path
#               STALE_FIX=1 touches the candidate tree first (see the comment in the phase)
#   focused     recipe L23: --include-ignored cobalt_authority::tests keyed_profile_decisions
#   patch-bin   recipe L24-28: topology with the baseline, genesis hash, RELEASE/genesis sed, candidate bin build
#   rehearsal   recipe L29: scripts/cobalt-authority-loopback, then copies report.json and verified-*.json to SCRATCH/out
set -uo pipefail
SCR=$1 PHASE=$2 T=$1/tmp
export HOME=$SCR/home CARGO_HOME=$SCR/cargo RUSTUP_HOME=$SCR/rustup CARGO_TARGET_DIR=$T/target
export CARGO_BUILD_JOBS=1 CARGO_PROFILE_DEV_DEBUG=line-tables-only CARGO_INCREMENTAL=0
export PATH=$CARGO_HOME/bin:$PATH
umask 077
mkdir -p "$HOME"
[ -d "$CARGO_HOME/bin" ] || cp -a /usr/local/cargo/. "$CARGO_HOME/"
[ -d "$RUSTUP_HOME/toolchains" ] || cp -a /usr/local/rustup/. "$RUSTUP_HOME/"
common=(--offline --locked --config profile.test.package.fips205.opt-level=3 -p postfiat-node --features new-devnet-accounts)
quiet() { grep -vE '^\s*(Compiling|Downloaded|Downloading|Updating|Locking|Adding|Fresh|Blocking) |^info: (syncing|latest|downloading|installing)'; }
G=crates/node/src/cobalt_authority.rs
t0=$SECONDS
case $PHASE in
  fetch)
    rc=0
    for d in base candidate; do
      echo "== ($d) cargo fetch --locked"
      cd "$T/$d" || exit 3
      cargo fetch --locked 2>&1 | grep -vE "^\s*(Downloaded|Downloading) "; r=${PIPESTATUS[0]}; echo "fetch $d rc=$r"; [ "$r" = 0 ] || rc=$r
    done
    (cd "$T/candidate" && rustc --version && cargo --version)
    ;;
  base)
    cd "$T/base" || exit 3
    echo "== (base) cargo build ${common[*]} --profile test --bin postfiat-node --example validator_profile_network"
    cargo build "${common[@]}" --profile test --bin postfiat-node --example validator_profile_network 2>&1 | quiet
    rc=${PIPESTATUS[0]}; echo "build rc=$rc"; [ "$rc" = 0 ] || { echo "STEP $PHASE rc=$rc"; exit 0; }
    cp "$T/target/debug/postfiat-node" "$T/baseline"
    echo "== validator_profile_network <tmp>/fixture --keyed-testnet postfiat-testnet-1"
    "$T/target/debug/examples/validator_profile_network" "$T/fixture" --keyed-testnet postfiat-testnet-1 2>&1 | tail -20
    rc=${PIPESTATUS[0]}
    echo "fixture files: $(find "$T/fixture" -maxdepth 1 -type f -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ')"
    ;;
  cand-lib)
    cd "$T/candidate" || exit 3
    # STALE_FIX=1: the recipe shares CARGO_TARGET_DIR between both trees and git archive keeps commit mtimes, which
    # predate the base build; cargo then treats base-built workspace crates as fresh for the candidate. Touch the tree.
    if [ "${STALE_FIX:-0}" = 1 ]; then
      find "$T/candidate" -type f -exec touch -c {} +; echo "STALE_FIX: touched $(find "$T/candidate" -type f | wc -l) candidate files"
    fi
    echo "== (candidate) cargo test ${common[*]} --lib --no-run --message-format=json"
    cargo test "${common[@]}" --lib --no-run --message-format=json > "$T/build.jsonl" 2> "$T/build.err"
    rc=$?; quiet < "$T/build.err" | tail -20
    python3 -I -c 'import json, sys
for line in open(sys.argv[1]):
    try: m = json.loads(line)
    except ValueError: continue
    if m.get("target", {}).get("name") == "postfiat_node" and m.get("executable"): print(m["executable"])' "$T/build.jsonl" > "$T/libtest.path"
    echo "lib test executables: $(wc -l < "$T/libtest.path")"
    python3 -I -c 'import json, sys
cand = "path+file://" + sys.argv[2] + "/"
for line in open(sys.argv[1]):
    try: m = json.loads(line)
    except ValueError: continue
    if m.get("reason") == "compiler-artifact" and m["package_id"].startswith(cand) and m.get("fresh"):
        print("FRESH_REUSED", m["package_id"].split("#")[-1], m["filenames"][0].rsplit("/", 1)[-1])' "$T/build.jsonl" "$T/candidate" > "$T/fresh.txt"
    echo "candidate workspace crates reused as fresh: $(wc -l < "$T/fresh.txt")"; cat "$T/fresh.txt"
    ;;
  focused)
    cd "$T/candidate" || exit 3
    tests=$(cat "$T/libtest.path" 2>/dev/null)
    [ -x "$tests" ] || { echo "no lib test executable (cand-lib failed)"; echo "STEP $PHASE rc=5 elapsed=0s"; exit 0; }
    echo "== PROFILE_FIXTURE=<tmp>/fixture <libtest> --include-ignored cobalt_authority::tests keyed_profile_decisions"
    PROFILE_FIXTURE="$T/fixture" "$tests" --include-ignored cobalt_authority::tests keyed_profile_decisions 2>&1
    rc=$?
    ;;
  patch-bin)
    cd "$T/candidate" || exit 3
    hosts=127.0.0.1,127.0.0.1,127.0.0.1,127.0.0.1,127.0.0.1,127.0.0.1
    "$T/baseline" topology --genesis-file "$T/fixture/genesis.json" --base-port 45321 --rpc-base-port 45421 --hosts "$hosts" --output "$T/topology.json" >/dev/null
    rc=$?; echo "topology rc=$rc"
    hash=$(python3 -I -c 'import json, re, sys
h = json.load(open(sys.argv[1]))["genesis_hash"]
assert re.fullmatch("[a-f0-9]{96}", h), h
print(h)' "$T/topology.json") || { echo "STEP $PHASE rc=4"; exit 0; }
    echo "genesis_hash $hash"
    cp "$G" "$T/cobalt_authority.orig.rs"
    sed -i "s/const RELEASE: Option<u64> = None;/const RELEASE: Option<u64> = Some(2);/;s/digest == TESTNET_GENESIS/digest == \"$hash\"/" "$G"
    echo "== diff after the recipe's sed (L27)"; diff -u "$T/cobalt_authority.orig.rs" "$G" | sed 1,2d
    echo "changed lines: $(diff "$T/cobalt_authority.orig.rs" "$G" | grep -c '^>')"
    echo "== (candidate, patched) cargo build ${common[*]} --profile test --bin postfiat-node"
    cargo build "${common[@]}" --profile test --bin postfiat-node 2>&1 | quiet
    rc=${PIPESTATUS[0]}
    ;;
  rehearsal)
    cd "$T/candidate" || exit 3
    echo "== scripts/cobalt-authority-loopback --work <tmp> --binary <tmp>/target/debug/postfiat-node --baseline <tmp>/baseline --fixture <tmp>/fixture --libtest <libtest>"
    scripts/cobalt-authority-loopback --work "$T" --binary "$T/target/debug/postfiat-node" --baseline "$T/baseline" \
      --fixture "$T/fixture" --libtest "$(cat "$T/libtest.path")" > "$T/rehearsal.out" 2>&1
    rc=$?; cat "$T/rehearsal.out"
    run=$(head -1 "$T/rehearsal.out")
    mkdir -p "$SCR/out"
    if [ -d "$run" ]; then
      cp "$run"/report.json "$run"/verified-*.json "$SCR/out/" 2>/dev/null
      for f in "$run"/node-*.log; do echo "== $(basename "$f"): $(wc -l < "$f") lines, last 3:"; tail -3 "$f"; done
    fi
    echo "copied: $(find "$SCR/out" -maxdepth 1 -type f -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ')"
    ;;
  C1|C2|C3|C4)
    # Negative controls that re-run the PR's loopback script on a mutated copy (C1, C2) or a mutated fixture copy
    # (C3, C4), with the same binaries. Line numbers in a traceback are the original script's (same-line edits).
    cd "$T/candidate" || exit 3
    W=$T/ctl-$PHASE fx=$T/fixture
    rm -rf "$W"; mkdir -p "$W"
    cp scripts/cobalt-authority-loopback "$W/loopback"
    mutate() { python3 -I -c 'import sys
p, old, new = sys.argv[1:]
s = open(p).read()
assert s.count(old) == 1, ("match count", s.count(old))
open(p, "w").write(s.replace(old, new))' "$W/loopback" "$1" "$2" || { echo "mutation did not apply"; echo "STEP $PHASE rc=6"; exit 0; }; }
    regen() { # <key path> <value>: fixture copy with one genesis field changed
      cp -a "$T/fixture" "$W/fixture"; fx=$W/fixture
      python3 -I -c 'import json, sys
p, key, val = sys.argv[1], sys.argv[2].split("."), int(sys.argv[3])
d = json.load(open(p)); o = d
for k in key[:-1]: o = o[k]
print("genesis", sys.argv[2], o[key[-1]], "->", val); o[key[-1]] = val
json.dump(d, open(p, "w"))' "$fx/genesis.json" "$1" "$2"; }
    case $PHASE in
      C1) mutate 'install(0, "new", "validator_keys.json")' 'install(0, "active", "validator_keys.json")' ;; # rotation: keep the old key
      C2) mutate '            start(5)
' '            start(5, baseline)
' ;; # catch-up: peer 5 joins with the baseline binary
      C3) regen dex_fill_budget_v1_activation_height 1000000 ;; # genesis: not the one the candidate was patched for
      C4) regen validator_profile.governance_threshold 2 ;; # threshold: council threshold 2 of 1 member
    esac
    echo "== mutated script vs PR script:"; diff scripts/cobalt-authority-loopback "$W/loopback" | sed 's/^/  /'
    "$W/loopback" --work "$W" --binary "$T/target/debug/postfiat-node" --baseline "$T/baseline" \
      --fixture "$fx" --libtest "$(cat "$T/libtest.path")" > "$W/out.txt" 2>&1
    rc=$?
    grep -vE '^\s+(at |File "/usr)' "$W/out.txt" | tail -25
    line=$(grep -oE 'File "[^"]*/loopback", line [0-9]+' "$W/out.txt" | grep -oE '[0-9]+$' | paste -sd '>' -)
    grep -E '^[A-Za-z]+Error: ' "$W/out.txt" | tail -1 | sed 's/^/CONTROL_ERROR /'
    if grep -q 'Database already open' "$W/out.txt"; then verdict=INVALID_F3
    elif [ "$rc" != 0 ]; then verdict=KILLED; else verdict=SURVIVED; fi
    echo "CONTROL $PHASE rc=$rc verdict=$verdict failing_script_line=${line:-none}"
    ;;
  C5|C6)
    # Controls on copies of the green run's stores (read-only on the originals).
    run=$(head -1 "$T/rehearsal.out"); B=$T/target/debug/postfiat-node W=$T/ctl-$PHASE
    [ -d "$run/node-5" ] || { echo "no green run dir"; echo "STEP $PHASE rc=5"; exit 0; }
    rm -rf "$W"; mkdir -p "$W"
    if [ "$PHASE" = C5 ]; then
      # registry-count: the script's L236 rule with node 5 held to the full-node count (3 instead of 2)
      bad=0
      for i in 0 1 2 3 4 5; do
        got=$("$B" verify-governance --data-dir "$run/node-$i" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["validator_registry_update_count"])')
        ok=$([ "$got" = 3 ] && echo pass || echo FAIL); [ "$ok" = pass ] || bad=$((bad + 1))
        echo "node-$i validator_registry_update_count=$got expected(mutated)=3 $ok"
      done
      rc=$bad; verdict=$([ "$bad" -gt 0 ] && echo KILLED || echo SURVIVED)
      echo "CONTROL C5 rc=$rc verdict=$verdict failing_script_line=$([ "$bad" -gt 0 ] && echo 236 || echo none)"
    else
      # tampered-record: one bit flipped mid-file in node-1's ledger-engine WAL (C6) and block archive (C6b, info)
      rc=0
      for k in wal/0000000000000002 archive/0000000000000001; do
        rm -rf "$W/n"; cp -a "$run/node-1" "$W/n"; f=$W/n/ledger-engine/$k
        off=$(( $(stat -c %s "$f") / 2 ))
        python3 -I -c 'import sys
p, o = sys.argv[1], int(sys.argv[2]); d = bytearray(open(p, "rb").read()); d[o] ^= 1; open(p, "wb").write(d)' "$f" "$off"
        fails=0
        for c in verify-blocks verify-state verify-governance; do
          "$B" "$c" --data-dir "$W/n" > "$W/o" 2> "$W/e"; r=$?; [ "$r" = 0 ] || fails=$((fails + 1))
          echo "$k bit0@$off $c rc=$r $(head -1 "$W/e")"
        done
        id=$([ "$k" = "${k#wal}" ] && echo C6b || echo C6)
        echo "CONTROL $id rc=$fails verdict=$([ "$fails" -gt 0 ] && echo KILLED || echo SURVIVED) failing_script_line=none"
      done
      rm -rf "$W/n"
    fi
    ;;
  *) echo "unknown phase $PHASE"; exit 2 ;;
esac
echo "STEP $PHASE rc=$rc elapsed=$((SECONDS - t0))s"
