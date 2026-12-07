#!/usr/bin/env bash
# Concurrent / sequential start trials of transport-validator-node + rpc-serve on one
# keyed-ledger data dir (PR #593 review, task_593b). Runs INSIDE a throwaway --network none
# rust:1.95.0-bookworm container: $PFBIN/postfiat-node (ro), /w = scratch, test keys only.
#   race.sh template DIR                 2-validator keyed-ledger genesis (ledger engine from height 1), n0 only
#   race.sh trials LABEL DIR MODE N      N trials on fresh copies of DIR/n0; MODE concurrent|sequential|solo
# concurrent: rpc-serve starts OFFSET ms after transport-validator-node, OFFSET from a fixed sweep
# (not tuned to any result). sequential: rpc-serve starts only after the validator loop logged
# "started". solo: rpc-serve alone, no validator loop (control: the dir and binary start cleanly
# without a second process). A trial is ok when, within 45 s, rpc-serve wrote its ready file, the validator loop
# started, both processes are still running and neither stderr contains storage_writer_busy.
# One TRIAL line per trial; a final TRIALS line with counts. Exit 0 always (the caller grades).
set -uo pipefail
N=${PFBIN:-/pfbin}/postfiat-node
OFFSETS=(0 0 10 25 50 100 200 400 800 1600)
now_ms() { date +%s%3N; }
alive() { local st; st=$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null) && [ "$st" != Z ]; }
cmd=$1
case $cmd in
template)
  d=/w/$2; mkdir -p "$d" && cd "$d" || exit 2
  python3 -c 'import json; print(json.dumps(dict(chain_id="pr593-lockorder", protocol_version=1, validator_count=2,
    native_supply_atoms=1000000000, replicated_state_v2_activation_height=1, ordered_history_v2_activation_height=1,
    ledger_engine_row_version=1, ledger_engine_activation_height=1, consensus_v2_activation_height=1)))' > genesis.json
  "$N" init --data-dir n0 --node-id validator-0 --genesis-file genesis.json --faucet-key-output faucet.json > /dev/null || exit 1
  "$N" topology --genesis-file genesis.json --base-port 27700 --rpc-base-port 27800 --hosts 127.0.0.1,127.0.0.1 --output topo.json > /dev/null || exit 1
  python3 -c 'import json,sys; g=json.load(open(sys.argv[1])); print("template: genesis ledger_engine_activation_height=%s row_version=%s" % (g.get("ledger_engine_activation_height"), g.get("ledger_engine_row_version")))' genesis.json
  echo "template: redb $( [ -s n0/postfiat-state-v1.redb ] && echo present || echo MISSING )"
  ;;
trials)
  label=$2; tpl=/w/$3; mode=$4; n=$5
  ok=0; bad=0
  for i in $(seq 1 "$n"); do
    t=/w/$label-$mode-$i; rm -rf "$t"; mkdir -p "$t"; cp -a "$tpl/n0" "$tpl/topo.json" "$t/"; cd "$t" || exit 2
    off=0; [ "$mode" = concurrent ] && off=${OFFSETS[$(( (i - 1) % ${#OFFSETS[@]} ))]}
    t0=$(now_ms)
    p1=""; : > tvn.err
    if [ "$mode" != solo ]; then
      POSTFIAT_PREWARM_SHIELDED_VERIFIER=1 setsid "$N" transport-validator-node --data-dir n0 --topology topo.json \
        --unsafe-devnet-file-signer --key-file n0/validator_keys.json --vote-dir votes --heartbeat-ms 1000 \
        > tvn.out 2> tvn.err < /dev/null &
      p1=$!
    fi
    if [ "$mode" = concurrent ]; then
      sleep "$(printf '%d.%03d' $((off / 1000)) $((off % 1000)))"
    elif [ "$mode" = sequential ]; then
      for _ in $(seq 1 900); do grep -q '"event":"started"' tvn.err 2>/dev/null && break; alive $p1 || break; sleep 0.05; done
    fi
    t1=$(now_ms)
    setsid "$N" rpc-serve --data-dir n0 --port 27800 --bind-host 127.0.0.1 --ready-file rpc.ready \
      > rpc.out 2> rpc.err < /dev/null &
    p2=$!
    rpc_ms=-; loop_ms=-; [ "$mode" = solo ] && loop_ms=n/a
    while [ $(( $(now_ms) - t0 )) -lt 45000 ]; do
      [ "$rpc_ms" = - ] && [ -e rpc.ready ] && rpc_ms=$(( $(now_ms) - t0 ))
      [ "$loop_ms" = - ] && grep -q '"event":"started"' tvn.err 2>/dev/null && loop_ms=$(( $(now_ms) - t0 ))
      [ "$rpc_ms" != - ] && [ "$loop_ms" != - ] && break
      { { [ -z "$p1" ] || alive $p1; } && alive $p2; } || break
      sleep 0.05
    done
    sleep 1
    s1=n/a; [ -n "$p1" ] && { s1=running; alive $p1 || { wait $p1; s1="exit=$?"; }; }
    s2=running; alive $p2 || { wait $p2; s2="exit=$?"; }
    busy=$(cat tvn.err rpc.err | grep -c storage_writer_busy)
    rfail=$(cat tvn.err rpc.err | grep -c 'storage recovery failed')
    v=ok
    { [ "$rpc_ms" = - ] || [ "$loop_ms" = - ] || { [ "$s1" != running ] && [ "$s1" != n/a ]; } || [ "$s2" != running ] || [ "$busy" != 0 ]; } && v=FAIL
    [ $v = ok ] && ok=$((ok + 1)) || bad=$((bad + 1))
    echo "TRIAL $label $mode $i offset_ms=$off rpc_start_ms=$((t1 - t0)) rpc_ready_ms=$rpc_ms loop_started_ms=$loop_ms tvn=$s1 rpc=$s2 writer_busy=$busy recovery_failed=$rfail $v"
    if [ $v = FAIL ]; then
      grep -h -m2 -E 'storage_writer_busy|storage recovery failed|^error' tvn.err rpc.err | cut -c1-300 | sed 's/^/  stderr: /'
    fi
    # stop both: SIGTERM to each process group, SIGKILL after 10 s (reported, not hidden)
    was=(); for p in "$p1" "$p2"; do if [ -z "$p" ]; then was+=(none); elif alive "$p"; then was+=(up); else was+=(exited); fi; done
    for p in $p1 $p2; do kill -TERM -- "-$p" 2>/dev/null; done
    hows=()
    for k in 0 1; do
      p=$p1; [ $k = 1 ] && p=$p2
      if [ -z "$p" ]; then hows+=(not-started); continue; fi
      how=TERM; [ "${was[$k]}" = exited ] && how=already-exited; for _ in $(seq 1 100); do alive "$p" || break; sleep 0.1; done
      alive "$p" && { how=KILL; kill -KILL -- "-$p" 2>/dev/null; }
      hows+=("$how")
    done
    wait 2>/dev/null
    echo "STOP $label $mode $i tvn=${hows[0]} rpc=${hows[1]}"
  done
  echo "TRIALS $label $mode n=$n ok=$ok fail=$bad"
  ;;
*) echo "usage: see header" >&2; exit 2 ;;
esac
