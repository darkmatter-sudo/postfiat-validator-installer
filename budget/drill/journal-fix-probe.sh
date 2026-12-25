#!/usr/bin/env bash
# One measured pair of runs on this host for ./journal-fix-run.sh (fed over `bash -s` to the sentry):
#   heal   `systemctl start pft-imagescan-heal.service`: the real on-demand unit (no timer; systemd unloads it after
#          the run, so `systemctl show` has no InvocationID for it any more)
#   false  `systemd-run -G --unit=pft-budget-drill-false.service /bin/sh -c 'sleep 3; exec /bin/false'`: a collected
#          transient unit that exits 1 (the 3 s sleep keeps it alive past the sampler's 1 s poll, so it is measured)
# For each: the start exit code, `systemctl show` right after, the invocation id from PID 1's journal entries, and the
# pft-budget sampler's `final` record for that invocation (waits up to WAIT s for the sampler to write it).
# Usage: bash journal-fix-probe.sh PHASE [WAIT]   (agent user with sudo -n; read-only except the two runs)
set -uo pipefail
phase=${1:?usage: journal-fix-probe.sh PHASE [WAIT]}
wait_s=${2:-45}
data=/var/lib/pft-budget/samples.jsonl
drill=pft-budget-drill-false.service

last_inv() { # unit -> INVOCATION_ID of PID 1's newest entry for it
  sudo -n journalctl -q --no-pager -o json -n 1 _PID=1 "UNIT=$1" | jq -r '.INVOCATION_ID // empty'
}
record() { # kind unit inv -> prints the sampler's final record (or a NO_RECORD line)
  local kind=$1 unit=$2 inv=$3 r="" i
  for ((i = 0; i < wait_s; i++)); do
    r=$(sudo -n tail -n 400 "$data" | jq -c --arg u "$unit" --arg i "$inv" 'select(.kind == "final" and .unit == $u and .inv == $i)')
    [ -n "$r" ] && break
    sleep 1
  done
  if [ -n "$r" ]; then
    echo "RECORD $phase $kind $(jq -c '{v, unit, inv, result, result_source, exit_status, runtime_sec, samples, peak_unrecl_bytes}' <<<"$r") after ${i}s"
  else
    echo "NO_RECORD $phase $kind unit=$unit inv=$inv after ${wait_s}s"
  fi
}

echo "probe $phase $(date -u +%FT%TZ) sampler helper sha256 $(sha256sum /usr/local/lib/pft-budget/budget.py | cut -c1-64)"
sudo -n systemctl start pft-imagescan-heal.service
echo "heal start exit $?"
echo "heal systemctl show after: $(systemctl show -p LoadState -p InvocationID -p Result pft-imagescan-heal.service | tr '\n' ' ')"
inv=$(last_inv pft-imagescan-heal.service)
echo "heal invocation (PID 1 journal): $inv"
record heal pft-imagescan-heal.service "$inv"

sudo -n systemd-run -q -G --wait --unit="$drill" -p StandardOutput=null /bin/sh -c 'sleep 3; exec /bin/false'
echo "false systemd-run exit $?"
echo "false systemctl show after: $(systemctl show -p LoadState -p InvocationID -p Result "$drill" | tr '\n' ' ')"
inv=$(last_inv "$drill")
echo "false invocation (PID 1 journal): $inv"
sudo -n journalctl -q --no-pager -o json _PID=1 "UNIT=$drill" "INVOCATION_ID=$inv" |
  jq -r '"  journal: \((.MESSAGE_ID // "-")[0:8]) \(.MESSAGE)"'
record false "$drill" "$inv"
