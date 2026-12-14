#!/usr/bin/env bash
# rpcbudget capture: passive, read-only count of every RPC request that reaches postfiatd.
# Runs tcpdump inside the node container's network namespace (eth0 + lo), so it sees
# requests from docker-proxy (host loopback callers), from bridge peers and from
# `docker exec` callers alike, each exactly once. Nothing on the node is changed;
# stopping tcpdump ends the measurement.
# usage: capture.sh CONTAINER SECONDS OUTDIR
set -euo pipefail
ctr=${1:?container}; secs=${2:?seconds}; out=${3:?outdir}
for t in docker nsenter tcpdump timeout sha256sum; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
[[ $secs =~ ^[0-9]+$ ]] || { echo "SECONDS must be an integer" >&2; exit 2; }
mkdir -p "$out"; chmod 700 "$out"
pid=$(docker inspect -f '{{.State.Pid}}' "$ctr")
[[ $pid =~ ^[1-9][0-9]*$ ]] || { echo "container $ctr not running" >&2; exit 2; }
filter='tcp and (port 5005 or port 6005 or port 6006 or port 50051)'
pcap="$out/$ctr.pcap"
echo "CAPTURE_START $(date -u +%FT%TZ) container=$ctr seconds=$secs"
echo "IMAGE $(docker inspect -f '{{.Config.Image}} {{.Image}}' "$ctr")"
echo "FILTER $filter"
rc=0
timeout --signal=INT "$secs" nsenter -t "$pid" -n tcpdump -i any -nn -s 0 -U -w "$pcap" "$filter" 2>&1 || rc=$?
# timeout returns 124 when it ended tcpdump on schedule
[[ $rc -eq 0 || $rc -eq 124 ]] || { echo "CAPTURE_FAIL tcpdump rc=$rc"; exit 1; }
echo "CAPTURE_END $(date -u +%FT%TZ) rc=$rc bytes=$(stat -c %s "$pcap")"
echo "PCAP_SHA256 $(sha256sum "$pcap" | cut -d' ' -f1)"
