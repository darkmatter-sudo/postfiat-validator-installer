#!/usr/bin/env bash
# Throwaway 2-validator loopback devnet for the PR #509 real-export review.
# Runs INSIDE a --network none rust:1.95.0-bookworm container: /bin509 = PR head
# binary (ro), /w = empty scratch dir. Fresh devnet keys, never published.
# Usage: devnet.sh <min-height>
set -uo pipefail
N=/bin509/postfiat-node; MIN=${1:-12}; cd /w || exit 2
V=2; CA=(--chain-id pr509-devnet --validators "$V" --activation-height 1 --heartbeat-activation-height 1)
x() { { printf '$'; printf ' %q' "$@"; printf '\n'; } >&2; "$@"; }
height() { python3 -c 'import json,sys; print(json.load(sys.stdin)["block_height"])' 2>/dev/null; }
x "$N" topology-consensus-v2 "${CA[@]}" --base-port 27650 --output topo.json >/dev/null || exit 1
x "$N" init-consensus-v2 --data-dir n0 "${CA[@]}" --node-id validator-0 --faucet-key-output faucet.json >/dev/null || exit 1
x "$N" validator-keys --data-dir n0 --validators "$V" >/dev/null || exit 1
mkdir n1   # same file set as scripts/devnet-up
for f in genesis.json governance.json ledger.json blocks.json batch_archive.json mempool.json \
  ordered_batches.json receipts.json shielded.json bridge.json faucet_account.json \
  validator_registry.json validator_registry_genesis.json chain_tip.json; do cp n0/$f n1/$f; done
cp -p n0/validator_keys.json n0/.integrity.key n1/
printf '{\n  "node_id": "validator-1",\n  "status": "initialized",\n  "last_run_unix": 0\n}\n' > n1/node_state.json
x "$N" storage-integrity-migrate-legacy --data-dir n1 --offline-confirmed >/dev/null || exit 1
export POSTFIAT_PREWARM_SHIELDED_VERIFIER=1
pids=()
for i in 0 1; do
  mkdir -p votes$i
  x "$N" transport-validator-node --unsafe-devnet-json-storage --data-dir n$i --topology topo.json \
    --unsafe-devnet-file-signer --key-file n$i/validator_keys.json --vote-dir votes$i \
    --heartbeat-ms 500 --poll-ms 100 > node$i.out 2> node$i.err &
  pids+=($!)
done
h=0
for t in $(seq 1 180); do
  sleep 5
  h=$("$N" status --data-dir n0 2>/dev/null | height); h1=$("$N" status --data-dir n1 2>/dev/null | height)
  echo "t=$((t * 5))s validator-0 height=${h:-?} validator-1 height=${h1:-?}"
  [ "${h:-0}" -ge "$MIN" ] && break
  kill -0 "${pids[0]}" "${pids[1]}" 2>/dev/null || { echo "a validator exited early"; break; }
done
echo "stopping both validators (SIGTERM)"
kill -TERM "${pids[@]}" 2>/dev/null; wait
echo "validator-loop block events: n0=$(grep -c '"event":"block"' node0.err) n1=$(grep -c '"event":"block"' node1.err)"
grep -i '^error' node0.err node1.err | head -5
[ "${h:-0}" -ge "$MIN" ] || exit 1
