#!/usr/bin/env bash
# test-am-inhibit.sh: offline test of the quiet-alerts inhibit rules in alerts/alertmanager.yml (amtool cannot test
# inhibits). Starts a THROWAWAY Alertmanager (pinned image, published on 127.0.0.1 only, own container network:
# its webhooks point at the container's own loopback, so nothing is delivered anywhere), posts synthetic alerts
# through the v2 API and checks which ones are inhibited. Removes the container on exit.
# Usage: bash quiet-alerts/tests/test-am-inhibit.sh      Exit 0 = every case as expected.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
AM_IMAGE="prom/alertmanager:v0.35.0@sha256:e638797febd034838eca8b98cdbd46f951e9bf7f178777aa8669167406a9946c"
PORT="${PORT:-19093}"; NAME="qa-am-inhibit-$$"; URL="http://127.0.0.1:$PORT"
for t in docker curl jq; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1; }
trap cleanup EXIT
echo "alertmanager inhibit test - $(date -u +%FT%TZ) - HEAD $(git rev-parse HEAD)"
echo "image: $AM_IMAGE"
cfg="$(readlink -f "${AM_CFG:-alerts/alertmanager.yml}")"   # AM_CFG=FILE: run the cases against another config (RED)
echo "config: ${AM_CFG:-alerts/alertmanager.yml}"
docker run -d --name "$NAME" -p "127.0.0.1:$PORT:9093" -v "$cfg:/etc/am.yml:ro" "$AM_IMAGE" \
  --config.file=/etc/am.yml --cluster.listen-address= >/dev/null || exit 2
for _ in $(seq 1 30); do curl -sf "$URL/-/ready" >/dev/null && break; sleep 1; done
curl -sf "$URL/-/ready" >/dev/null || { echo "alertmanager not ready"; exit 2; }

post() {  # post one firing alert: label pairs k=v ...
  local j='{}' kv
  for kv in "$@"; do j="$(jq -c --arg k "${kv%%=*}" --arg v "${kv#*=}" '. + {($k): $v}' <<<"$j")"; done
  curl -sf -XPOST -H 'Content-Type: application/json' "$URL/api/v2/alerts" \
    -d "[{\"labels\": $j, \"annotations\": {\"summary\": \"synthetic\"}}]" >/dev/null || { echo "post failed"; exit 2; }
}
rc=0
expect() {  # expect ALERTNAME LABEL=VALUE inhibited|active
  local got
  got="$(curl -sf "$URL/api/v2/alerts?inhibited=true&silenced=true&active=true" | jq -r --arg a "$1" \
    --arg k "${2%%=*}" --arg v "${2#*=}" '.[] | select(.labels.alertname==$a and .labels[$k]==$v)
      | if (.status.inhibitedBy|length) > 0 then "inhibited" else "active" end')"
  if [ "$got" = "$3" ]; then echo "  ok   $1{$2}: $got"; else echo "  FAIL $1{$2}: expected $3, got '${got:-absent}'"; rc=1; fi
}

echo; echo "case 1: validator not full (exporter rule) + statewatch NotFullAny for both containers"
post alertname=PFTNodeNotFull instance=node:9877 job=postfiat severity=warning page=yes
post alertname=PFTNodeNotFullAny instance=node:9877 job=postfiat container=postfiatd reason=not-full severity=critical page=yes
post alertname=PFTNodeNotFullAny instance=node:9877 job=postfiat container=postfiatd-sentry reason=not-full severity=critical page=yes
echo; echo "case 2: validator disk critical (exporter rule) + dockerdisk HostDiskAbove90 for both hosts"
post alertname=PFTDiskSpaceCritical instance=node:9877 job=postfiat severity=critical page=yes
post alertname=PFTHostDiskAbove90 host=validator severity=critical page=yes
post alertname=PFTHostDiskAbove90 host=sentry severity=critical page=yes
sleep 3   # inhibition is evaluated on read, but give the API a moment to ingest
expect PFTNodeNotFull instance=node:9877 active
expect PFTNodeNotFullAny container=postfiatd inhibited
expect PFTNodeNotFullAny container=postfiatd-sentry active
expect PFTDiskSpaceCritical instance=node:9877 active
expect PFTHostDiskAbove90 host=validator inhibited
expect PFTHostDiskAbove90 host=sentry active

echo; echo "case 3 (control, fresh Alertmanager): NotFullAny for the validator container with no exporter alert is NOT inhibited"
docker rm -f "$NAME" >/dev/null
docker run -d --name "$NAME" -p "127.0.0.1:$PORT:9093" -v "$cfg:/etc/am.yml:ro" "$AM_IMAGE" \
  --config.file=/etc/am.yml --cluster.listen-address= >/dev/null || exit 2
for _ in $(seq 1 30); do curl -sf "$URL/-/ready" >/dev/null && break; sleep 1; done
post alertname=PFTNodeNotFullAny instance=node:9877 job=postfiat container=postfiatd reason=unreadable severity=critical page=yes
post alertname=PFTHostDiskAbove90 host=validator severity=critical page=yes
sleep 3
expect PFTNodeNotFullAny container=postfiatd active
expect PFTHostDiskAbove90 host=validator active
echo; echo "RESULT: $([ "$rc" = 0 ] && echo PASS || echo FAIL) (exit $rc)"
exit "$rc"
