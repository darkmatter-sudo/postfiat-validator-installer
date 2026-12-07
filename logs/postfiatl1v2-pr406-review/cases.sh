#!/usr/bin/env bash
# Loopback timing cases for postfiatl1v2 PR #406 (catch-up total deadline), base vs head.
# Runs INSIDE a --network none rust:1.95.0-bookworm container:
#   /pr/{base,head}/postfiat-node      the CLI built at each revision (ro)
#   /pr/{base,head}/probe              the bin's unit-test binary with pr406_probe.rs (ro)
#   /h/pr406_servers.py                stdlib loopback peers (ro); /w = empty scratch dir
# Every case runs base then head (REVS="head" limits a dry run to one revision) and compares the outcome with the expected one:
#   ok-fast  answer ok in < 1000 ms        late-ok  answer ok only after >= 1800 ms
#   err-fast error in < 1000 ms            err0     error naming the 0 timeout
#   err-slow error only after >= 60000 ms
#   hung     still running when this script's CAP (seconds) ran out; killed by timeout(1)
# Trickle gaps stay far below the timeout (20-50 ms vs 500 ms): a gap stretched past an
# inactivity timeout by CPU throttling would end the read early and hide the behaviour.
# Throwaway devnet keys under /w, never published.
set -uo pipefail
cd /w || exit 2
CHECKS=0; MISMATCH=0
ts() { date -u +%H:%M:%S; }
now_ms() { echo $(( $(date +%s%N) / 1000000 )); }

SRVPID=""
srv_start() {   # srv_start MODE PORT [args]
  python3 -I /h/pr406_servers.py "$@" > srv.ready 2>> srv.log &
  SRVPID=$!
  for _ in $(seq 1 50); do grep -q READY srv.ready 2>/dev/null && return 0; sleep 0.1; done
  echo "# server $1 did not report READY"; return 1
}
srv_stop() { kill "$SRVPID" 2>/dev/null; wait "$SRVPID" 2>/dev/null; SRVPID=""; rm -f srv.ready; }

# grade CASE REV EXPECT ELAPSED_MS RESULT_TEXT
grade() {
  local c=$1 v=$2 want=$3 ms=$4 res=$5 got
  case "$res" in ok*) got=ok ;; hung*) got=hung ;; *) got=err ;; esac
  local verdict=MISMATCH
  case "$want" in
    ok-fast)  [ "$got" = ok ] && [ "$ms" -lt 1000 ] && verdict=ok ;;
    late-ok)  [ "$got" = ok ] && [ "$ms" -ge 1800 ] && verdict=ok ;;
    err-fast) [ "$got" = err ] && [ "$ms" -lt 1000 ] && verdict=ok ;;
    err0)     [ "$got" = err ] && grep -q '0 duration timeout' <<<"$res" && verdict=ok ;;
    hung)     [ "$got" = hung ] && verdict=ok ;;
    err-slow) [ "$got" = err ] && [ "$ms" -ge 60000 ] && verdict=ok ;;
  esac
  CHECKS=$((CHECKS + 1)); [ "$verdict" = ok ] || MISMATCH=$((MISMATCH + 1))
  echo "CASE $c $v expected=$want got=$got elapsed_ms=$ms $verdict"
  echo "  result $(printf '%s' "$res" | tr '\n' ' ' | cut -c1-400)"
}

# transport CASE TIMEOUT_MS EXPECT_BASE EXPECT_HEAD MODE [server args]
transport() {
  local c=$1 t=$2 eb=$3 eh=$4 mode=$5 v want out line ms res; shift 5
  echo "## $c transport timeout_ms=$t server: $mode $*"
  for v in ${REVS:-base head}; do
    [ "$v" = base ] && want=$eb || want=$eh
    : > srv.log
    srv_start "$mode" 27702 --tip-file /w/tip.json "$@" || { MISMATCH=$((MISMATCH + 1)); continue; }
    out=$(PR406_PEER_PORT=27702 PR406_TIMEOUT_MS=$t PR406_TIP_FILE=/w/tip.json TMPDIR=/w \
      timeout -k 5 60 /pr/"$v"/probe --ignored --exact pr406_probe::pr406_transport_probe --nocapture --test-threads 1 2>&1)
    line=$(grep -o 'PROBE .*' <<<"$out")
    srv_stop
    sed 's/^/  /' srv.log
    if [ -z "$line" ]; then echo "  no PROBE line; tail: $(tail -5 <<<"$out" | tr '\n' ' ')"; MISMATCH=$((MISMATCH + 1)); continue; fi
    echo "  $line"
    ms=$(sed -n 's/.* elapsed_ms=\([0-9]*\) .*/\1/p' <<<"$line")
    res=$(sed -n 's/.* elapsed_ms=[0-9]* //p' <<<"$line")
    grade "$c" "$v" "$want" "$ms" "$res"
  done
}

# direct CASE TIMEOUT_MS EXPECT_BASE EXPECT_HEAD PORT [MODE server args]
# PORT 27711 = the real rpc-serve; anything else starts pr406_servers.py there.
direct() {
  local c=$1 t=$2 eb=$3 eh=$4 port=$5 v want out rc t0 ms; shift 5
  echo "## $c direct rpc-catch-up timeout_ms=$t port=$port server: ${*:-real rpc-serve}"
  for v in ${REVS:-base head}; do
    [ "$v" = base ] && want=$eb || want=$eh
    : > srv.log
    if [ $# -gt 0 ]; then srv_start "$1" "$port" "${@:2}" || { MISMATCH=$((MISMATCH + 1)); continue; }; fi
    rm -rf "/w/cu-$c-$v"
    echo "  \$ postfiat-node rpc-catch-up --data-dir n0 --source-host 127.0.0.1 --source-rpc-port $port --timeout-ms $t --work-dir cu-$c-$v"
    t0=$(now_ms)
    out=$(timeout -k 5 "${CAP:-60}" /pr/"$v"/postfiat-node rpc-catch-up --data-dir n0 --source-host 127.0.0.1 \
      --source-rpc-port "$port" --timeout-ms "$t" --work-dir "/w/cu-$c-$v" 2>&1); rc=$?
    ms=$(( $(now_ms) - t0 ))
    [ $# -gt 0 ] && srv_stop
    sed 's/^/  /' srv.log
    echo "  # exit=$rc"
    if [ "$rc" = 124 ]; then res="hung: killed by timeout(1) after ${CAP:-60}s; output: $out"
    elif [ "$rc" = 0 ]; then res="ok $(python3 -c 'import json,sys; r=json.load(sys.stdin); print(json.dumps({k: r.get(k) for k in ("schema","status","source_height","local_height_after","applied_count")}))' <<<"$out" 2>&1)"
    else res="err $(head -1 <<<"$out")"; fi
    grade "$c" "$v" "$want" "$ms" "$res"
  done
}

echo "# $(ts) cases start; python $(python3 --version 2>&1)"
for v in ${REVS:-base head}; do echo "# $v postfiat-node sha256 $(sha256sum /pr/"$v"/postfiat-node | cut -c1-64)  probe sha256 $(sha256sum /pr/"$v"/probe | cut -c1-64)"; done
N=/pr/head/postfiat-node
V=2; CA=(--chain-id pr406-devnet --validators "$V" --activation-height 1 --heartbeat-activation-height 1)
echo "# $(ts) throwaway devnet data dirs (2 validators, loopback only, temporary keys)"
"$N" topology-consensus-v2 "${CA[@]}" --base-port 27650 --output topo.json > /dev/null || exit 1
"$N" init-consensus-v2 --data-dir n0 "${CA[@]}" --node-id validator-0 --faucet-key-output faucet.json > /dev/null || exit 1
"$N" validator-keys --data-dir n0 --validators "$V" > /dev/null || exit 1
mkdir n1
for f in genesis.json governance.json ledger.json blocks.json batch_archive.json mempool.json \
  ordered_batches.json receipts.json shielded.json bridge.json faucet_account.json \
  validator_registry.json validator_registry_genesis.json chain_tip.json; do cp n0/$f n1/$f; done
cp -p n0/validator_keys.json n0/.integrity.key n1/
printf '{\n  "node_id": "validator-1",\n  "status": "initialized",\n  "last_run_unix": 0\n}\n' > n1/node_state.json
"$N" storage-integrity-migrate-legacy --data-dir n1 --offline-confirmed > /dev/null || exit 1
"$N" rpc-serve --unsafe-devnet-json-storage --data-dir /w/n1 --spool-dir /w/spool1 --ready-file /w/rpc1.ready \
  --bind-host 127.0.0.1 --port 27711 --max-requests 1000000 >> rpc1.out 2>> rpc1.err < /dev/null &
RPCPID=$!
for _ in $(seq 1 60); do [ -s /w/rpc1.ready ] && break; sleep 0.5; done
echo "# $(ts) rpc-serve validator-1 on 127.0.0.1:27711 ready=$([ -s /w/rpc1.ready ] && echo yes || echo NO)"

echo "# == validator-transport path (TransportCatchUpSession::read via transport_catch_up_call, method status)"
transport T1-fast          200 ok-fast  ok-fast  fast-transport
transport T2-trickle-3s    500 late-ok  err-fast trickle-transport --gap-ms 20 --hold-s 3
transport T3-trickle-5s    500 late-ok  err-fast trickle-transport --gap-ms 50 --hold-s 5
transport T4-never-answer  200 err-fast err-fast never-answer --hold-s 3
transport T5-never-read    200 err-fast err-fast never-read --hold-s 3
transport T6-timeout-0     0   err0     err-fast fast-transport
transport T7-never-accept  200 err-fast err-fast never-accept

echo "# == direct rpc-catch-up path (rpc_catch_up_call, transport_source None)"
direct R1-fast-real        200 ok-fast  ok-fast  27711
direct R2-fast-proxy       200 ok-fast  ok-fast  27721 fast-rpc --upstream 27711
direct R3-trickle-3s       500 late-ok  late-ok  27722 trickle-rpc --upstream 27711 --gap-ms 20 --hold-s 3
direct R4-trickle-5s       500 late-ok  late-ok  27723 trickle-rpc --upstream 27711 --gap-ms 50 --hold-s 5
direct R5-never-answer     200 err-fast err-fast 27724 never-answer --hold-s 3
direct R6-never-read       200 err-fast err-fast 27725 never-read --hold-s 3
direct R7-timeout-0        0   err0     err0     27711
CAP=15 direct R8-never-accept 200 hung hung 27726 never-accept
CAP=200 direct R9-never-accept-full 200 err-slow err-slow 27727 never-accept

kill -TERM "$RPCPID" 2>/dev/null; wait "$RPCPID" 2>/dev/null
echo "SUMMARY checks=$CHECKS mismatches=$MISMATCH"
echo "# $(ts) cases end"
[ "$MISMATCH" = 0 ]
