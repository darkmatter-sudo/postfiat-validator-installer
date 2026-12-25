#!/usr/bin/env bash
# Capture real systemd journal entries for the budget.py journal fallback tests (tests/fixtures/journal-*.jsonl).
# On this host (run it on the validator and on the sentry) it starts short transient units with `systemd-run -G`
# (collected after exit, so `systemctl show` has no InvocationID for them afterwards: exactly the on-demand case):
#   ok      /bin/true                                  -> "Deactivated successfully" (success)
#   exit    sh -c 'exit 3'                             -> Main process exited status=3, Failed with result 'exit-code'
#   signal  python3 os.kill(own pid, SIGKILL)          -> Main process exited code=killed status=9, result 'signal'
#           (not SIGTERM: a service killed by SIGTERM/HUP/INT/PIPE counts as success; not sh -c 'kill -9 $$':
#           systemd-run expands $$ in the command line itself)
#   oom     MemoryMax=16M python3 allocating 256 MiB   -> result 'oom-kill' (a real cgroup OOM kill)
#   twice   the same unit name run twice (exit 1, then exit 0): two invocations in one unit's journal
# and copies the last pft-imagescan-heal.service run (a real on-demand unit). Unit names start with budgetfx-, not
# pft-, so pft-budget's sampler (UNIT_GLOB pft-*.service) never measures them. The OOM run triggers kernwatch's
# PFTKernel* class=oom alerts: create an Alertmanager silence for this host first (the caller does, see README).
# Output: PID 1's entries for each unit (journalctl -o json --output-fields=...), minus __CURSOR/_BOOT_ID (ids of
# this machine and boot), one file per host: OUT (default ./journal-<HOSTLABEL>.jsonl), plus a summary on stdout.
# Usage: sudo bash journal-fixtures.sh HOSTLABEL [OUT]
set -euo pipefail
label=${1:?usage: journal-fixtures.sh HOSTLABEL [OUT]}
[[ $label =~ ^[a-z]+$ ]] || { echo "HOSTLABEL must be a word like validator" >&2; exit 3; }
out=${2:-./journal-$label.jsonl}
[ "$(id -u)" = 0 ] || { echo "run as root (systemd-run, journalctl of PID 1)" >&2; exit 3; }
fields=MESSAGE_ID,MESSAGE,UNIT,INVOCATION_ID,UNIT_RESULT,EXIT_CODE,EXIT_STATUS
tag=$(date -u +%H%M%S)
since=$(date -u +%s)

run() { # kind, extra systemd-run args..., -- command...
  local kind=$1 unit="budgetfx-$1-$tag.service" rc
  shift
  set +e
  systemd-run -q -G --wait --unit="$unit" -p StandardOutput=null "$@"
  rc=$?
  set -e
  echo "RUN $kind unit=$unit systemd-run rc=$rc"
}
run ok /bin/true
run exit /bin/sh -c 'exit 3'
run signal /usr/bin/python3 -I -c 'import os; os.kill(os.getpid(), 9)'
run oom -p MemoryMax=16M -p MemorySwapMax=0 /usr/bin/python3 -I -c 'x = b"a" * (256 << 20)'
tw="budgetfx-twice-$tag.service"
for st in 1 0; do
  set +e
  systemd-run -q -G --wait --unit="$tw" -p StandardOutput=null /bin/sh -c "exit $st"
  rc=$?
  set -e
  echo "RUN twice#$st unit=$tw systemd-run rc=$rc"
done
sleep 2 # journald: let PID 1's last entries land
heal=$(journalctl -q --no-pager -o json _PID=1 UNIT=pft-imagescan-heal.service MESSAGE_ID=7ad2d189f7e94e70a38c781354912448 |
  tail -n 1 | python3 -I -c 'import json,sys; print(json.loads(sys.stdin.read() or "{}").get("INVOCATION_ID", ""))')
: >"$out"
for u in ok exit signal oom twice; do
  journalctl -q --no-pager -o json --output-fields="$fields" --since="@$since" _PID=1 "UNIT=budgetfx-$u-$tag.service" >>"$out"
done
if [ -n "$heal" ]; then
  journalctl -q --no-pager -o json --output-fields="$fields" _PID=1 UNIT=pft-imagescan-heal.service "INVOCATION_ID=$heal" >>"$out"
fi
python3 -I - "$out" "$label" <<'EOF'
import json, sys
path, label = sys.argv[1], sys.argv[2]
rows = [json.loads(x) for x in open(path)]
for r in rows:
    for k in ("__CURSOR", "_BOOT_ID"):
        r.pop(k, None)
    r["_FIXTURE_HOST"] = label
with open(path, "w") as f:
    f.write("".join(json.dumps(r, sort_keys=True) + "\n" for r in rows))
seen = {}
for r in rows:
    seen.setdefault((r["UNIT"], r["INVOCATION_ID"]), []).append(
        r.get("UNIT_RESULT") or ("exit %s/%s" % (r["EXIT_CODE"], r["EXIT_STATUS"]) if "EXIT_CODE" in r else "")
    )
for (u, inv), what in seen.items():
    print("FIXTURE", label, u, inv, " | ".join(w for w in what if w) or "-", f"({len(what)} entries)")
print("ROWS", len(rows), path)
EOF
