#!/usr/bin/env bash
# Supplementary check for the PR #594 review comment (task_bda7): does the manifest check suggested
# for the runbook (sha256sum -c over bundle.json's file records, run in the bundle dir before the
# migrate line) pass on an untouched bundle and refuse the tampered ledger.json from matrix case
# tamper-runbook? Runs in a throwaway --network none container with the head tree and head binary.
# Usage (inside the container, cwd = head tree): suggestion-check.sh <node-binary> <scratch-dir>
set -uo pipefail
NODE=$1 W=$2
FAILS=0
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
mkdir -p "$W"
env POSTFIAT_NODE_BIN="$NODE" VALIDATORS=2 CHAIN_ID=postfiat-pr594-review OUT_DIR="$W/bundles" \
  PRIVATE_OUT_DIR="$W/private" TMPDIR="$W" REMOTE_DATA_ROOT="$W/remote" REMOTE_LOG_ROOT="$W/log" \
  BINARY_PATH="$NODE" scripts/testnet-config-bundle > "$W/gen.txt" 2>&1
echo "# generator exit=$?"
B=$(dirname "$(sed -n 's/^manifest=//p' "$W/gen.txt")")
manifest_check() { (cd "$1" && jq -r '.files[] | "\(.sha256)  \(.path)"' bundle.json | sha256sum -c -); }
echo '$ (cd BUNDLE && jq -r '"'"'.files[] | "\(.sha256)  \(.path)"'"'"' bundle.json | sha256sum -c -)   # untouched bundle'
manifest_check "$B"; rc=$?; echo "# exit=$rc"
check "untouched bundle: suggested manifest check exits 0" [ "$rc" = 0 ]
cp -r "$B" "$W/tampered"
python3 -I - "$W/tampered/ledger.json" <<'PY'
import re, sys
p = sys.argv[1]; raw = open(p, "rb").read().decode()
m = re.search(r'"balance": ?(\d+)', raw)
new = str(int(m.group(1)) + 1)
open(p, "wb").write((raw[: m.start(1)] + new + raw[m.end(1):]).encode())
print(f"tamper: ledger.json first balance {m.group(1)} -> {new}")
PY
echo '$ (cd TAMPERED && jq -r ... bundle.json | sha256sum -c -)   # same tamper as matrix case tamper-runbook'
manifest_check "$W/tampered" > "$W/t.txt" 2>&1; rc=$?; cat "$W/t.txt"; echo "# exit=$rc"
check "tampered bundle: suggested manifest check exits 1 and names only ledger.json" \
  [ "$rc" = 1 ] && [ "$(grep -c 'FAILED' "$W/t.txt")" -ge 1 ] && [ "$(grep ': FAILED' "$W/t.txt")" = "ledger.json: FAILED" ]
echo "# suggestion-check fails=$FAILS"
[ "$FAILS" = 0 ]
