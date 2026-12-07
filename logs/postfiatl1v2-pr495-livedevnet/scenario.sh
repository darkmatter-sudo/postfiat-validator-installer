#!/usr/bin/env bash
# Base vs head chain_watch.py (postfiatl1v2 PR #495) against a throwaway 2-validator
# loopback devnet. Runs INSIDE a --network none rust:1.95.0-bookworm container:
# /bin495 = postfiat-node built at the PR base (ro), /cw/{base,head}/chain_watch.py
# (ro), /w = empty scratch dir. Fresh devnet keys, never published. No notifier:
# an alert is only chain_watch's exit code 1.
# Every check runs base and head back to back on their own state files and
# compares each exit code with the expected one.
set -uo pipefail
N=/bin495/postfiat-node; cd /w || exit 2
V=2; CA=(--chain-id pr495-devnet --validators "$V" --activation-height 1 --heartbeat-activation-height 1)
RPC0=28650; RPC1=28651
EP="validator-0=127.0.0.1:$RPC0,validator-1=127.0.0.1:$RPC1"
CW=(--rpc-endpoints "$EP" --heartbeat-seconds 30 --stall-heartbeats 2 --bad-checks 2 --repeat-alert-seconds 3600 --json)
MISMATCH=0; CHECKS=0
x() { { printf '$'; printf ' %q' "$@"; printf '\n'; } >&2; "$@"; }
height() { "$N" status --data-dir "n$1" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["block_height"])' 2>/dev/null; }
ts() { date -u +%H:%M:%S; }

# check <scenario> <label> <expected-base-exit> <expected-head-exit>
check() {
  local sc=$1 label=$2 eb=$3 eh=$4 v want out rc
  for v in base head; do
    [ "$v" = base ] && want=$eb || want=$eh
    out=$(python3 -I /cw/$v/chain_watch.py "${CW[@]}" --state-file "/w/state-$sc-$v.json" 2>&1); rc=$?
    CHECKS=$((CHECKS + 1))
    local verdict=ok; [ "$rc" = "$want" ] || { verdict=MISMATCH; MISMATCH=$((MISMATCH + 1)); }
    echo "CHK $sc $label $v wall=$(ts) exit=$rc expected=$want $verdict"
    echo "  msg   $(printf '%s' "$out" | python3 -c 'import json,sys; r=json.load(sys.stdin); print(json.dumps({k: r[k] for k in ("ok","alert","recovered","validators_up","height","stalled_seconds","bad_checks","message")}))' 2>/dev/null || printf '%s' "$out")"
    echo "  state $(cat "/w/state-$sc-$v.json")"
  done
}
rpc_start() {
  local i=$1 port=$2
  "$N" rpc-serve --unsafe-devnet-json-storage --data-dir "/w/n$i" --spool-dir "/w/spool$i" \
    --ready-file "/w/rpc$i.ready" --bind-host 127.0.0.1 --port "$port" --max-requests 1000000 \
    >> "rpc$i.out" 2>> "rpc$i.err" < /dev/null &
  RPCPID[$i]=$!
  for _ in $(seq 1 60); do [ -s "/w/rpc$i.ready" ] && break; sleep 0.5; done
  echo "# $(ts) rpc-serve validator-$i on 127.0.0.1:$port pid=${RPCPID[$i]} ready=$([ -s "/w/rpc$i.ready" ] && echo yes || echo NO)"
}
rpc_stop() {
  kill -TERM "${RPCPID[$1]}" 2>/dev/null; wait "${RPCPID[$1]}" 2>/dev/null
  rm -f "/w/rpc$1.ready"; echo "# $(ts) rpc-serve validator-$1 stopped (SIGTERM)"
}
wait_height_above() {   # wait_height_above <h> <max-seconds>
  local h=$1 t
  for t in $(seq 1 "$2"); do
    [ "$(height 0)" -gt "$h" ] 2>/dev/null && { echo "# $(ts) height $(height 0) > $h after ${t}s"; return 0; }
    sleep 1
  done
  echo "# $(ts) height still $(height 0) (not > $h) after $2s"; return 1
}

wait_synced() {   # both data dirs at the same height (no 1-block propagation lag)
  local t
  for t in $(seq 1 "$1"); do
    [ "$(height 0)" = "$(height 1)" ] && { echo "# $(ts) both validators at height $(height 0)"; return 0; }
    sleep 0.5
  done
  echo "# $(ts) validators not level after $1 tries: $(height 0)/$(height 1)"; return 1
}

echo "# $(ts) devnet setup (2 validators, loopback only, temporary keys)"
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
VPID=()
for i in 0 1; do
  mkdir -p votes$i
  # Started directly (not through x) so $! is the node itself and SIGSTOP/SIGCONT reach it.
  echo "\$ $N transport-validator-node --unsafe-devnet-json-storage --data-dir n$i --topology topo.json --unsafe-devnet-file-signer --key-file n$i/validator_keys.json --vote-dir votes$i --heartbeat-ms 500 --poll-ms 100" >&2
  "$N" transport-validator-node --unsafe-devnet-json-storage --data-dir n$i --topology topo.json \
    --unsafe-devnet-file-signer --key-file n$i/validator_keys.json --vote-dir votes$i \
    --heartbeat-ms 500 --poll-ms 100 > node$i.out 2> node$i.err &
  VPID+=($!)
done
RPCPID=()
rpc_start 0 "$RPC0"; rpc_start 1 "$RPC1"
wait_height_above 2 300 || exit 1
echo "# chain_watch args (both versions): ${CW[*]} --state-file /w/state-<scenario>-<version>.json"
echo "# stall threshold = 30 s x 2 = 60 s; devnet blocks arrive every ~8 s"

echo "## A. no-fault control: 8 checks ~15 s apart, healthy chain (expect exit 0 for both)"
# Each check is taken when both data dirs report the same height: a 1-block propagation
# lag is reported as "validators disagree" by base and head alike (pre-existing, not #495).
for n in 1 2 3 4 5 6 7 8; do wait_synced 60; check nofault "c$n" 0 0; [ $n = 8 ] || sleep 15; done

echo "## B. stopped RPC, then frozen height inside the cooldown (fix under review)"
wait_synced 60
check outage b1-healthy 0 0
rpc_stop 1
check outage b2-down-1 0 0
sleep 5
check outage b3-down-2 1 1
F=$(height 0)
kill -STOP "${VPID[@]}"; echo "# $(ts) both transport-validator-node processes SIGSTOPped at height $F (rpc-serve validator-0 keeps answering)"
age() { python3 -c 'import json,sys,time; s=json.load(open(sys.argv[1])); print(int(time.time()-s["height_since"]))' "/w/state-outage-$1.json"; }
# Checks every 10 s while the next one is still well short of the 60 s threshold, then
# one check once the head state's tracked height is >= 62 s old (both versions share it).
n=0
while sleep 10; [ "$(age head)" -le 45 ]; do
  n=$((n + 1)); [ "$n" -le 8 ] || { echo "height did not freeze (still $(height 0))"; exit 1; }
  check outage "b4-pre-$n" 0 0
done
while [ "$(age head)" -lt 62 ]; do sleep 1; done
echo "# $(ts) tracked height age: base $(age base)s head $(age head)s (threshold 60 s)"
check outage b4-stall-due 0 1
echo "## C. repeat suppression: same problems, inside the cooldown (expect exit 0 for both)"
for n in 1 2 3; do sleep 10; check outage "c$n-repeat" 0 0; done
echo "# frozen height still $(height 0) (was $F)"

echo "## D. recovery"
kill -CONT "${VPID[@]}"; echo "# $(ts) validators SIGCONT"
rpc_start 1 "$RPC1"
wait_height_above "$F" 180
wait_synced 60
check outage d1-recovered 0 0

echo "## E. fresh outage after recovery: alerts again after 2 checks (expect 0 then 1 for both)"
wait_synced 60
rpc_stop 1
check outage e1-down-1 0 0
sleep 5
check outage e2-down-2 1 1
rpc_start 1 "$RPC1"
H=$(height 0); wait_height_above "$H" 120
wait_synced 60
check outage e3-recovered 0 0

echo "## F. mixed kinds (pre-existing, base and head alike): one 1-block-lag 'disagree' check"
echo "##    followed by ONE 'not answering' check alerts, because bad_checks counts any problem kind"
# Each try uses fresh state files (scenario mixedN), so a try that missed the lag leaves no
# bad_checks behind for the next one.
got=no
for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
  for _ in $(seq 1 60); do [ "$(height 0)" != "$(height 1)" ] && break; sleep 0.5; done
  echo "# $(ts) data-dir heights now $(height 0)/$(height 1)"
  check "mixed$n" f1-lag 0 0
  if grep -q '"validators disagree' "/w/state-mixed$n-head.json" && grep -q '"validators disagree' "/w/state-mixed$n-base.json"; then got=yes; break; fi
done
echo "# disagree check captured by both versions in try $n: $got"
if [ "$got" = yes ]; then
  rpc_stop 1
  check "mixed$n" f2-down-1 1 1
  rpc_start 1 "$RPC1"
  H=$(height 0); wait_height_above "$H" 120
  wait_synced 60
  check "mixed$n" f3-recovered 0 0
else
  echo "MIXED-NOT-CAPTURED"; MISMATCH=$((MISMATCH + 1))
fi

echo "# $(ts) teardown"
rpc_stop 0; rpc_stop 1
kill -TERM "${VPID[@]}" 2>/dev/null; wait "${VPID[@]}" 2>/dev/null
echo "validator-loop block events: n0=$(grep -c '"event":"block"' node0.err) n1=$(grep -c '"event":"block"' node1.err)"
grep -i '^error' node0.err node1.err rpc0.err rpc1.err | head -5
echo "SCENARIO checks=$CHECKS mismatches=$MISMATCH"
[ "$MISMATCH" = 0 ]
