#!/usr/bin/env bash
# Throwaway loopback devnet for the PR #510 real-capture review (task_59e3).
# Runs INSIDE a --network none rust:1.95.0-bookworm container: $PFBIN/postfiat-node
# (ro), /w = scratch. Fresh devnet test keys, never published.
#   devnet.sh init  DIR CHAIN            2-validator consensus-v2 devnet under /w/DIR
#   devnet.sh start DIR                  start both transport-validator-node processes
#   devnet.sh wait  DIR MIN              wait until validator-0 height >= MIN (max 600 s)
#   devnet.sh stop  DIR                  SIGTERM both validators, wait for exit
#   devnet.sh stall DIR SECONDS ["I.."]  SIGSTOP validators (default both) for SECONDS, then SIGCONT
#   devnet.sh serve DIR PORT             start rpc-serve on 127.0.0.1:PORT for /w/DIR/n0
#   devnet.sh unserve DIR                SIGTERM that rpc-serve
#   devnet.sh single DIR CHAIN           control: a 1-validator devnet (shows the refusal)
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
single)
  init "$3" 1
  vstart 0
  for _ in $(seq 1 120); do alive "$(cat node0.pid)" || break; sleep 1; done
  if alive "$(cat node0.pid)"; then echo "single: validator still running after 120 s"; kill -TERM "$(cat node0.pid)"; exit 1; fi
  wait "$(cat node0.pid)"; rc=$?
  echo "single: 1-validator transport-validator-node exited rc=$rc: $(grep -m1 '^error' node0.err)"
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
  echo "stop: both validators exited; validator-0 height=$(height n0) validator-1 height=$(height n1)"
  ;;
stall)
  cd "$d" || exit 2
  h0=$(height n0)   # read before the stop: a status read of a stopped validator's dir blocks
  pids=(); for i in ${4:-0 1}; do pids+=("$(cat "node$i.pid")"); done
  kill -STOP "${pids[@]}" && echo "stall: validator(s) ${4:-0 1} SIGSTOP at validator-0 height=$h0"
  sleep "$3"; kill -CONT "${pids[@]}" && echo "stall: SIGCONT after $3 s"
  ;;
serve)
  cd "$d" || exit 2; mkdir -p spool; rm -f rpc.ready
  { printf '$'; printf ' %q' "$N" rpc-serve --unsafe-devnet-json-storage --data-dir n0 --spool-dir spool --ready-file rpc.ready \
      --bind-host 127.0.0.1 --port "$3" --max-requests 1000000; printf '\n'; } >&2
  setsid "$N" rpc-serve --unsafe-devnet-json-storage --data-dir n0 --spool-dir spool --ready-file rpc.ready \
    --bind-host 127.0.0.1 --port "$3" --max-requests 1000000 >> rpc.out 2>> rpc.err < /dev/null &
  echo $! > rpc.pid
  for _ in $(seq 1 120); do [ -s rpc.ready ] && { echo "serve: rpc-serve ready on 127.0.0.1:$3"; exit 0; }; sleep 0.5; done
  echo "serve: rpc-serve NOT ready"; tail -3 rpc.err; exit 1
  ;;
unserve)
  cd "$d" || exit 2; kill -TERM "$(cat rpc.pid)" 2>/dev/null
  while alive "$(cat rpc.pid)"; do sleep 0.5; done; echo "unserve: rpc-serve stopped"
  ;;
*) echo "usage: see header" >&2; exit 2 ;;
esac
