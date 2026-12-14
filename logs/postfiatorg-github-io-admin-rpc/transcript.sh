#!/usr/bin/env bash
# Evidence transcript for the postfiatorg.github.io validator-guide fix "host RPC on localhost:5005 is non-admin".
# Read-only on a node built with the official guide (compose container `postfiatd`, ports 127.0.0.1:5005:5005):
# no config change, about ten RPC calls. Run as a user that may use docker:
#   bash transcript.sh BASE_SHA GUIDE_FILE...     (the patched content/ and static/agents/ validator-setup.md)
# Prints no peer addresses: only the bridge gateway entry (a private address) is shown from `blacklist`.
set -uo pipefail
BASE="${1:?BASE_SHA}"; shift; [ "$#" -ge 1 ] || { echo "usage: bash transcript.sh BASE_SHA GUIDE_FILE..."; exit 2; }; C=postfiatd
RAW=https://raw.githubusercontent.com/postfiatorg/postfiatorg.github.io
step() { printf '\n== %s\n' "$*"; }
run() { printf '$ %s\n' "$*"; "$@"; printf '(exit %s)\n' "$?"; }
for t in docker curl jq sha256sum awk; do command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 2; }; done
echo "transcript start $(date -u +%FT%TZ) | $(grep -oP "^PRETTY_NAME=\"\K[^\"]+" /etc/os-release) | rootful docker: $(docker info -f '{{if .SecurityOptions}}{{range .SecurityOptions}}{{if eq . "name=rootless"}}no{{end}}{{end}}{{end}}' | grep -q no && echo no || echo yes)"

step "a. guide text at the pinned base $BASE (both copies)"
for p in content/validator-setup.md static/agents/validator-setup.md; do
  printf '%s: ' "$p"; curl -fsS "$RAW/$BASE/$p" | grep -n 'Local admin RPC still reachable' || echo "NOT FOUND"
done

step "b. running image (guide-built node, unchanged)"
IMG=$(docker inspect -f '{{.Image}}' "$C")
run docker inspect -f 'image_id={{.Image}} tag={{.Config.Image}}' "$C"
run docker image inspect -f 'repo_digests={{json .RepoDigests}}' "$IMG"
run docker port "$C" 5005
NET=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$C")
GW=$(docker network inspect -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' "$NET")
echo "network=$NET bridge_gateway=$GW"

step "c. pristine image configuration (throwaway container, --network none, removed on exit)"
run docker run --rm --network none --entrypoint /bin/sh "$IMG" -c \
  'sha256sum /etc/postfiatd/postfiatd.cfg; grep -n -A4 "^\[port_rpc_admin_local\]" /etc/postfiatd/postfiatd.cfg'

step "d. host call, admin method: peers (expect Forbidden)"
run curl -s -w '\nhttp_code=%{http_code}\n' http://localhost:5005/ -X POST -H "Content-Type: application/json" -d '{"method": "peers", "params": [{}]}'

step "e. host call, public method: server_info (expect success)"
curl -s http://localhost:5005/ -X POST -H "Content-Type: application/json" -d '{"method": "server_info", "params": [{}]}' \
  | jq -c '.result | {status, server_state: .info.server_state, build_version: .info.build_version}'

step "f. host IPv6 loopback (expect no listener: the mapping is IPv4 127.0.0.1 only)"
run curl -s -m 3 -o /dev/null -w 'http_code=%{http_code}\n' 'http://[::1]:5005/'

for GUIDE in "$@"; do
step "g. the documented command, extracted from the patched guide and run exactly as written (output summarised, no addresses)"
echo "guide file: $(basename "$(dirname "$GUIDE")")/$(basename "$GUIDE") sha256 $(sha256sum < "$GUIDE" | cut -d' ' -f1)"
CMD=$(awk '/^- Host RPC on `http:\/\/localhost:5005\/`/ {f=1} f && /^  ```bash$/ {b=1; next} b && /^  ```$/ {exit} b {sub(/^  /, ""); print}' "$GUIDE")
[ -n "$CMD" ] || { echo "command block not found"; exit 1; }
printf '%s\n' "$CMD" | sed 's/^/  | /'; echo "  command sha256: $(printf '%s\n' "$CMD" | sha256sum | cut -d' ' -f1)"
bash -c "$CMD" | jq -c '.result | {status, peers: (.peers | length)}'
done

step "h. admin blacklist (threshold 0, from inside the container): the entry for the bridge gateway"
curl -s -o /dev/null http://localhost:5005/ -X POST -H "Content-Type: application/json" -d '{"method": "server_info", "params": [{}]}'
docker exec "$C" curl -s http://localhost:5005/ -X POST -H "Content-Type: application/json" \
  -d '{"method": "blacklist", "params": [{"threshold": 0}]}' \
  | jq -c --arg gw "$GW" '.result | {status, entries: (keys | length - 1), gateway_entry: {($gw): .[$gw]}}'
echo "transcript end $(date -u +%FT%TZ)"
