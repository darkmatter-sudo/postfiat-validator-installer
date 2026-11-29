#!/usr/bin/env bash
# postfiatl1v2 #305 live proof, run inside the throwaway repro container
# (--network none). Usage: repro-305.sh <node> <verify> <head-runbook> <base-runbook>
# 1) issue reproduction (the issue's plain init): init a one-validator chain, build the account-tx index,
#    show the schemas the node wrote and run the base (v4) and head (v6) jq checks.
# 2) extract the "Rebuild and verify a validator generation" block verbatim from
#    each runbook (the only bash fence that starts with `set -eu`), print its
#    sha256 and run it against a fresh redb devnet validator (init-consensus-v2
#    --storage-activation-height 1 + one certified faucet transfer): head must exit 0,
#    base must exit 1 at its first schema check.
set -uo pipefail
NODE=$1 VERIFY=$2 HEAD_MD=$3 BASE_MD=$4
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
extract() { # print the bash fence whose first line is `set -eu`
  awk '/^```bash$/{inb=1; n=0; buf=""; next}
       inb && /^```$/{ if (first=="set -eu") { printf "%s", buf; c++ } inb=0; first=""; next}
       inb { if (n==0) first=$0; n++; buf=buf $0 "\n" }
       END { exit (c==1 ? 0 : 3) }' "$1"
}
plain() { # issue #305 reproduction dir: plain one-validator init; prints its path
  local d; d="$(mktemp -d)/validator-0"
  "$NODE" init --data-dir "$d" --chain-id probe --node-id validator-0 --validators 1 >/dev/null || return 1
  echo "$d"
}
fresh() { # one-validator devnet with redb transactional storage from height 1 and
  # one certified block (faucet transfer), so the runbook block's storage verifier
  # has a generation to check; prints its path. Throwaway keys stay in $w/private.
  local w d p a; umask 077
  w=$(mktemp -d); d=$w/validator-0; p=$w/private; mkdir -p "$p/keys"
  "$NODE" init-consensus-v2 --data-dir "$d" --chain-id probe --node-id validator-0 \
    --validators 1 --activation-height 1000000 --storage-activation-height 1 >/dev/null || return 1
  printf '%064d\n' 0 | tr 0 1 > "$p/seed.hex"
  "$NODE" wallet-keygen --chain-id probe --master-seed-hex-file "$p/seed.hex" --account-index 0 \
    --key-file "$p/w.key.json" --backup-file "$p/w.backup.json" > "$p/w.json" || return 1
  a=$(jq -r .address "$p/w.json")
  jq '{validators:[.validators[0]]}' "$d/validator_keys.json" > "$p/keys/validator-0.validator_keys.json"
  "$NODE" batch-transfer --data-dir "$d" --to "$a" --amount 100000000 --batch-file "$p/b.json" >/dev/null || return 1
  "$NODE" certify-batch --data-dir "$d" --batch-kind transparent --batch-file "$p/b.json" \
    --validator-key-dir "$p/keys" --proposal-file "$p/prop.json" --vote-dir "$p/votes" \
    --certificate-file "$p/cert.json" --height 1 >/dev/null || return 1
  "$NODE" apply-batch --data-dir "$d" --batch-file "$p/b.json" --certificate-file "$p/cert.json" \
    | jq -e 'all(.[]; .accepted == true)' >/dev/null || return 1
  echo "$d"
}
echo "# repro-305 start $(date -u +%FT%TZ)"
x sha256sum "$NODE" "$VERIFY" "$HEAD_MD" "$BASE_MD"
x jq --version
echo "# --- 1) issue reproduction"
DATA=$(plain) || { echo "# init failed"; exit 2; }
"$NODE" account-tx-index-build --data-dir "$DATA" | jq -c '{index_usable,disk_index_usable}' ; echo "# build exit=${PIPESTATUS[0]}"
x jq -c '{schema}' "$DATA/account_tx_index.json" "$DATA/account_tx_index_meta.json"
echo "# base runbook literals (v4):"
x jq -e '.schema == "postfiat-account-tx-index-v4"' "$DATA/account_tx_index.json"
x jq -e '.schema == "postfiat-account-tx-disk-index-v4"' "$DATA/account_tx_index_meta.json"
echo "# head runbook literals (v6):"
x jq -e '.schema == "postfiat-account-tx-index-v6"' "$DATA/account_tx_index.json"
x jq -e '.schema == "postfiat-account-tx-disk-index-v6"' "$DATA/account_tx_index_meta.json"
echo "# --- 2) verbatim runbook block, head and base"
for which in head base; do
  md=$HEAD_MD; [ "$which" = base ] && md=$BASE_MD
  blk=/tmp/block-$which.sh
  extract "$md" > "$blk"; echo "# extract $which exit=$? lines=$(wc -l < "$blk")"
  echo "# block-$which sha256 $(sha256sum < "$blk" | cut -d' ' -f1)"
  grep -n "schema ==" "$blk"
  DATA=$(fresh) || { echo "# devnet setup failed"; exit 2; }
  "$NODE" status --data-dir "$DATA" | jq -c '{block_height,storage:(.storage|{backend,generation,transactional_active})}'
  EVIDENCE=$(mktemp -d)/evidence
  st=$("$NODE" status --data-dir "$DATA")
  CHAIN=$(jq -r .chain_id <<<"$st") GENESIS=$(jq -r .genesis_hash <<<"$st")
  echo "# env $which: DATA=<fresh tmp>/validator-0 CHAIN=$CHAIN GENESIS=$GENESIS VALIDATOR=validator-0"
  echo "\$ env NODE=... VERIFY=... DATA=... EVIDENCE=... CHAIN=... GENESIS=... VALIDATOR=validator-0 bash block-$which.sh"
  env NODE="$NODE" VERIFY="$VERIFY" DATA="$DATA" EVIDENCE="$EVIDENCE" CHAIN="$CHAIN" GENESIS="$GENESIS" \
    VALIDATOR=validator-0 bash "$blk"
  rc=$?; echo "# block-$which exit=$rc"
  (cd "$EVIDENCE" && printf '%s ' *); echo
  jq -c '{index_usable,disk_index_usable,index_lag_blocks,disk_index_lag_blocks}' "$EVIDENCE/index-status.json"
  jq -c '{schema}' "$DATA/account_tx_index.json" "$DATA/account_tx_index_meta.json"
done
echo "# repro-305 done $(date -u +%FT%TZ)"
