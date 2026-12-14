#!/usr/bin/env bash
# rpcbudget threshold ladder (validator only).
# For each method (server_info, tx, account_tx limit 200) and rate (1 2 5 10 20 req/s)
# run ladder.py for STEP_S seconds inside a throwaway python:3.12-alpine container on the
# node's Docker network (own source address = own resource-manager entry), while:
#   * a watcher reads server_state/load_factor every 5 s through `docker exec` (admin,
#     never charged) into state.json, which the client checks every second;
#   * tcpdump records the ladder traffic only (not the docker-proxy or in-container callers);
#   * the ladder entries are read with `blacklist` before and after each step (an entry is
#     listed only while one of its connections is open, so short HTTP requests are usually
#     gone by then); the decay model is calibrated from the request index of the first
#     "warning": "load" instead (rpcbudget.py ladder). DECAY_READS adds idle reads.
# Stops: a method stops climbing at its first slowDown/disconnect; the whole ladder stops
# if the node leaves `full` or load_factor exceeds LF_MAX (the PFTHighLoadFactor level).
# postfiatd is never restarted or reconfigured. Idle gaps of >=135 s between steps
# (> 4 x 32 s decay window) let each step start from an empty entry.
# usage: ladder-run.sh OUTDIR   (env: CTR=postfiatd STEP_S=60 RATES="1 2 5 10 20"
#        METHODS="server_info tx account_tx" LF_MAX=10 GAP_S=135 DECAY_READS="")
set -euo pipefail
out=${1:?outdir}
CTR=${CTR:-postfiatd}; STEP_S=${STEP_S:-60}; RATES=${RATES:-"1 2 5 10 20"}
METHODS=${METHODS:-"server_info tx account_tx"}; LF_MAX=${LF_MAX:-10}; GAP_S=${GAP_S:-135}
DECAY_READS=${DECAY_READS:-}
IMG=${IMG:-python:3.12-alpine}
here=$(cd "$(dirname "$0")" && pwd)
for t in docker jq nsenter tcpdump timeout awk; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
[[ $CTR == postfiatd ]] || { echo "ladder runs on the validator container 'postfiatd' only" >&2; exit 2; }
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "image $IMG not present locally" >&2; exit 2; }
net=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$CTR" | awk '{print $1}')
nodeip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$CTR")
gw=$(docker network inspect -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' "$net")
[[ -n $net && -n $nodeip && -n $gw ]] || { echo "cannot resolve network/ip/gateway of $CTR" >&2; exit 2; }
mkdir -p "$out/state"; chmod 755 "$out/state"; out=$(cd "$out" && pwd)
admin() { docker exec "$CTR" curl -s -m 5 -d "$1" http://127.0.0.1:5005; }
log() { echo "$(date -u +%FT%TZ) $*"; }

log "LADDER_START ctr=$CTR net=$net node=$nodeip gateway=$gw step_s=$STEP_S rates=[$RATES] methods=[$METHODS] lf_max=$LF_MAX gap_s=$GAP_S"
log "IMAGE $(docker inspect -f '{{.Config.Image}} {{.Image}}' "$CTR")"

# public test data for tx/account_tx: the newest validated ledger with a transaction
txhash=""; acct=""
for back in $(seq 0 40); do
  li=$(admin '{"method":"ledger","params":[{"ledger_index":"validated"}]}' | jq -r '.result.ledger_index')
  j=$(admin "{\"method\":\"ledger\",\"params\":[{\"ledger_index\":$((li - back)),\"transactions\":true,\"expand\":true}]}")
  txhash=$(jq -r '.result.ledger.transactions[0].hash // empty' <<<"$j")
  acct=$(jq -r '.result.ledger.transactions[0].Account // empty' <<<"$j")
  [[ -n $txhash ]] && break
done
[[ -n $txhash && -n $acct ]] || { log "LADDER_FAIL no transaction found in the last 41 validated ledgers"; exit 1; }
log "TESTDATA tx=$txhash account=$acct ledger=$((li - back))"

# watcher: admin server_info every 5 s -> state.json (+ watcher log)
watch_state() {
  while :; do
    s=$(admin '{"method":"server_info","params":[{}]}' || true)
    st=$(jq -r '.result.info.server_state // "unknown"' <<<"$s" 2>/dev/null || echo unknown)
    lf=$(jq -r '.result.info.load_factor // 0' <<<"$s" 2>/dev/null || echo 0)
    printf '{"epoch":%s,"server_state":"%s","load_factor":%s}\n' "$(date +%s)" "$st" "$lf" > "$out/state/state.json.tmp"
    chmod 644 "$out/state/state.json.tmp"; mv -f "$out/state/state.json.tmp" "$out/state/state.json"
    echo "$(date -u +%FT%TZ) state=$st load_factor=$lf" >> "$out/watcher.log"
    sleep 5
  done
}
watch_state & wpid=$!
pid=$(docker inspect -f '{{.State.Pid}}' "$CTR")
nsenter -t "$pid" -n tcpdump -i any -nn -s 0 -U -w "$out/ladder.pcap" \
  "tcp port 5005 and not host $gw and not host 127.0.0.1" 2>"$out/tcpdump.err" & tpid=$!
cleanup() { kill "$wpid" "$tpid" 2>/dev/null || true; wait "$tpid" 2>/dev/null || true; }
trap cleanup EXIT
sleep 6

entries() {  # balance of every ladder address (docker network, not node, not gateway)
  admin '{"method":"blacklist","params":[{"threshold":0}]}' | jq -c --arg n "$nodeip" --arg g "$gw" \
    '.result | del(.status) | with_entries(select((.key | test("^172\\.(1[6-9]|2[0-9]|3[01])\\.")) and .key != $g and .key != $n))'
}

fails=0; aborted_all=0; n=0
for m in $METHODS; do
  case $m in
    server_info) params='{}' ;;
    tx) params="{\"transaction\":\"$txhash\"}" ;;
    account_tx) params="{\"account\":\"$acct\",\"ledger_index_min\":-1,\"ledger_index_max\":-1,\"limit\":200}" ;;
    *) echo "unknown method $m" >&2; exit 2 ;;
  esac
  for r in $RATES; do
    n=$((n + 1)); tag=$(printf '%02d-%s-%s' "$n" "$m" "$r")
    sleep "$GAP_S"
    log "STEP_START $tag before=$(entries)"
    rc=0
    timeout $((STEP_S + 30)) docker run --rm --network "$net" --read-only --cap-drop ALL \
      --security-opt no-new-privileges --memory 128m --cpus 1 -v "$here/ladder.py:/w/ladder.py:ro" \
      -v "$out/state:/s:ro" --name "pft-rpcbudget-ladder-$n" "$IMG" \
      python3 -I /w/ladder.py "http://$nodeip:5005" "$m" "$r" "$STEP_S" /s/state.json "$params" \
      > "$out/step-$tag.jsonl" || rc=$?
    log "STEP_END $tag rc=$rc after=$(entries)"
    for d in $DECAY_READS; do sleep "$d"; log "DECAY $tag +read entries=$(entries)"; done
    jq -s -c --arg tag "$tag" --argjson rate "$r" '
      [.[] | select(.t)] as $q
      | ($q | map(.latency_ms) | sort) as $l
      | {step: $tag, target_rate: $rate, sent: ($q | length),
         achieved_rate: (if ($q | length) > 1 then (($q | length) - 1) / (($q[-1].t) - ($q[0].t)) | . * 1000 | round / 1000 else null end),
         warnings: ($q | map(select(.warning == "load")) | length),
         first_warning_index: ($q | map(.warning == "load") | index(true)),
         slowdowns: ($q | map(select(.error == "slowDown")) | length),
         disconnects: ($q | map(select(.error == "disconnect")) | length),
         other_errors: ($q | map(select(.error and .error != "slowDown" and .error != "disconnect")) | length),
         p50_ms: (if ($l | length) > 0 then $l[(($l | length) * 0.5 | ceil) - 1] else null end),
         p95_ms: (if ($l | length) > 0 then $l[(($l | length) * 0.95 | ceil) - 1] else null end),
         end: ([.[] | select(.event)] | last)}' "$out/step-$tag.jsonl" | sed 's/^/STEP_SUMMARY /'
    st=$(tail -1 "$out/watcher.log")
    log "STATE $st"
    maxlf=$(awk '{split($3,a,"="); if (a[2]+0 > m) m = a[2]+0} END{print m+0}' "$out/watcher.log")
    if [[ $rc -eq 3 ]]; then
      reason=$(jq -r 'select(.event == "abort") | .reason' "$out/step-$tag.jsonl" | tail -1)
      if [[ $reason == slowDown || $reason == disconnect ]]; then
        log "METHOD_STOP $m at rate $r: $reason (higher rates of $m not run)"; break
      fi
      log "LADDER_ABORT $tag: $reason"; aborted_all=1; break 2
    elif [[ $rc -ne 0 ]]; then
      log "STEP_FAIL $tag rc=$rc"; fails=$((fails + 1)); aborted_all=1; break 2
    fi
    if awk -v m="$maxlf" -v x="$LF_MAX" 'BEGIN{exit !(m > x)}'; then
      log "LADDER_ABORT load_factor $maxlf > $LF_MAX"; aborted_all=1; break 2
    fi
  done
done
final=$(admin '{"method":"server_info","params":[{}]}' | jq -r '.result.info.server_state')
log "FINAL server_state=$final aborted_all=$aborted_all fails=$fails"
[[ $final == full ]] || fails=$((fails + 1))
log "LADDER_END fails=$fails"
[[ $fails -eq 0 ]]
