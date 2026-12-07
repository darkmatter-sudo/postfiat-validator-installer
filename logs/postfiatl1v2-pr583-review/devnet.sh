#!/usr/bin/env bash
# Throwaway loopback devnet for the PR #583 doctor latest-block review (task_3fd9).
# Runs INSIDE a --network none rust:1.95.0-bookworm container: $PFBIN/postfiat-node
# (ro), /w = scratch. Fresh devnet test keys, never published.
#   devnet.sh init  DIR CHAIN            2-validator consensus-v2 devnet under /w/DIR
#   devnet.sh start DIR                  start both transport-validator-node processes
#   devnet.sh wait  DIR MIN              wait until validator-0 height >= MIN (max 600 s)
#   devnet.sh stop  DIR                  SIGTERM both validators, wait for exit; exit 3 if they
#                                        stopped at different heights (a stop can land between
#                                        the two commits of one block; such a pair does not resume)
#   devnet.sh prune DIR UPTO RETAIN       offline history-prune of n0 and n1 (handoff from height 1), moves blocks into blocks.json
set -uo pipefail
N=${PFBIN:-/pfbin}/postfiat-node
x() { { printf '$'; printf ' %q' "$@"; printf '\n'; } >&2; "$@"; }
# alive PID: running and not a zombie (PID 1 of a throwaway container may not reap)
alive() { local st; st=$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null) && [ "$st" != Z ]; }
height() { "$N" status --data-dir "$1" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["block_height"])' 2>/dev/null; }
cmd=$1; d=/w/$2
init() {  # init DIR CHAIN VALIDATORS
  mkdir -p "$d" && cd "$d" || exit 2
  CA=(--chain-id "$1" --validators "$2" --activation-height 1 --heartbeat-activation-height 1)
  x "$N" topology-consensus-v2 "${CA[@]}" --base-port 27650 --output topo.json >/dev/null || exit 1
  x "$N" init-consensus-v2 --data-dir n0 "${CA[@]}" --node-id validator-0 --faucet-key-output faucet.json >/dev/null || exit 1
  x "$N" validator-keys --data-dir n0 --validators "$2" >/dev/null || exit 1
}
vstart() {  # vstart I
  mkdir -p "votes$1"
  { printf '$'; printf ' %q' "$N" transport-validator-node --unsafe-devnet-json-storage --data-dir "n$1" --topology topo.json \
      --unsafe-devnet-file-signer --key-file "n$1/validator_keys.json" --vote-dir "votes$1" --heartbeat-ms 500 --view-timeout-ms 3000 --round-timeout-ms 2000 --poll-ms 100; printf '\n'; } >&2
  POSTFIAT_PREWARM_SHIELDED_VERIFIER=1 setsid "$N" transport-validator-node --unsafe-devnet-json-storage --data-dir "n$1" \
    --topology topo.json --unsafe-devnet-file-signer --key-file "n$1/validator_keys.json" --vote-dir "votes$1" \
    --heartbeat-ms 500 --view-timeout-ms 3000 --round-timeout-ms 2000 --poll-ms 100 >> "node$1.out" 2>> "node$1.err" < /dev/null &
  echo $! > "node$1.pid"
}
case $cmd in
init)
  init "$3" 2
  mkdir n1   # same file set as scripts/devnet-up
  for f in genesis.json governance.json ledger.json blocks.json batch_archive.json mempool.json \
    ordered_batches.json receipts.json shielded.json bridge.json faucet_account.json \
    validator_registry.json validator_registry_genesis.json chain_tip.json; do cp n0/$f n1/$f; done
  cp -p n0/validator_keys.json n0/.integrity.key n1/
  printf '{\n  "node_id": "validator-1",\n  "status": "initialized",\n  "last_run_unix": 0\n}\n' > n1/node_state.json
  x "$N" storage-integrity-migrate-legacy --data-dir n1 --offline-confirmed >/dev/null || exit 1
  ;;
start)
  cd "$d" || exit 2; vstart 0; vstart 1
  ;;
wait)
  cd "$d" || exit 2
  for t in $(seq 1 120); do
    h=$(height n0)
    [ "${h:-0}" -ge "$3" ] && { echo "wait: validator-0 height=$h >= $3 after ~$(( (t - 1) * 5 ))s"; exit 0; }
    { alive "$(cat node0.pid)" && alive "$(cat node1.pid)"; } || { echo "wait: a validator exited early"; exit 1; }
    sleep 5
  done
  echo "wait: height ${h:-?} < $3 after 600 s"; exit 1
  ;;
stop)
  cd "$d" || exit 2
  for i in 0 1; do kill -TERM "$(cat node$i.pid)" 2>/dev/null; done
  for i in 0 1; do while alive "$(cat node$i.pid)"; do sleep 0.5; done; done
  h0=$(height n0); h1=$(height n1)
  echo "stop: both validators exited; validator-0 height=$h0 validator-1 height=$h1"
  [ -n "$h0" ] && [ "$h0" = "$h1" ] || { echo "stop: heights differ"; exit 3; }
  ;;
prune)
  cd "$d" || exit 2
  for i in 0 1; do
    x "$N" history-archive-handoff-create --data-dir "n$i" --from-height 1 --to-height "$3" --output "n$i-handoff.json" >/dev/null || exit 1
    x "$N" history-prune --data-dir "n$i" --up-to-height "$3" --archive-handoff-file "n$i-handoff.json" \
      --retain-recent-blocks "$4" --minimum-replay-window-blocks 1 >/dev/null || exit 1
  done
  echo "prune: n0/n1 pruned up to $3; n0 blocks.append.jsonl $( [ -e n0/blocks.append.jsonl ] && echo present || echo absent )"
  ;;
*) echo "usage: see header" >&2; exit 2 ;;
esac
