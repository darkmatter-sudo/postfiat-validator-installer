#!/usr/bin/env bash
# Read-only attribution check for the admin-blacklist gateway entry (task_e40c verification).
# Prints only the bridge-gateway entry, loopback/admin entries and per-type counts (no peer addresses).
set -uo pipefail
C=postfiatd
for t in docker curl jq; do command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 2; }; done
NET=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$C")
GW=$(docker network inspect -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' "$NET")
H='Content-Type: application/json'
bl() { # $1 = label
  local J; J=$(docker exec "$C" curl -s http://localhost:5005/ -X POST -H "$H" -d '{"method": "blacklist", "params": [{"threshold": 0}]}')
  printf '%s %s ' "$(date -u +%T)Z" "$1"
  jq -c --arg gw "$GW" '.result | del(.status) as $e
    | {gateway: ($e[$gw] // "absent"),
       loopback_or_admin: ($e | with_entries(select((.key | test("^(127\\.|::1|\\[::1\\])")) or .value.type == "admin"))),
       types: ([$e[] | .type] | group_by(.) | map({(.[0]): length}) | add)}' <<<"$J"
}
echo "attrib start $(date -u +%FT%TZ) | bridge_gateway=$GW"
echo "host sockets to 127.0.0.1:5005 (other host callers, count only): $(ss -Htn state established '( dport = :5005 )' | wc -l)"
bl "B0 baseline (no call from this script yet)"; sleep 3
bl "B1 +3s idle (decay / other host pollers only)"; sleep 3
echo '$ curl -s http://localhost:5005/ -X POST -H "Content-Type: application/json" -d {"method": "server_info", ...}   (host side)'
curl -s http://localhost:5005/ -X POST -H "$H" -d '{"method": "server_info", "params": [{}]}' | jq -c '.result | {status}'
bl "B2 after 1 host server_info"; sleep 3
echo '$ curl -s -w %{http_code} http://localhost:5005/ ... {"method": "peers"}   (host side, admin method)'
curl -s -o /dev/null -w 'http_code=%{http_code}\n' http://localhost:5005/ -X POST -H "$H" -d '{"method": "peers", "params": [{}]}'
bl "B3 after 1 host peers (Forbidden)"; sleep 3
echo '$ docker exec postfiatd curl -s http://localhost:5005/ -X POST -H "Content-Type: application/json" -d {"method": "peers", "params": [{}]}   (documented form)'
docker exec "$C" curl -s http://localhost:5005/ -X POST -H "$H" -d '{"method": "peers", "params": [{}]}' | jq -c '.result | {status, peers: (.peers | length)}'
bl "B4 after 1 docker exec peers"
echo "attrib end $(date -u +%FT%TZ)"
