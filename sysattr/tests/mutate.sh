#!/usr/bin/env bash
# Mutation controls for sysattr.py: each mutant is one exact text replacement (it must match exactly once,
# else "NOT APPLIED" counts as a harness failure). A copy of the analyzer is mutated in a scratch dir and
# tests/test_sysattr.py runs against it; the mutant is CAUGHT only when the suite fails AND the named test
# that guards it fails. The unmutated copy runs first from the same scratch dir and must pass.
# Usage: tests/mutate.sh        Exit: 0 all caught, 1 a mutant survived/not applied, 2 control failed.
# Mutant texts are literal code, single-quoted on purpose.
# shellcheck disable=SC2016
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../sysattr.py"
W="$(mktemp -d -p "${TMPDIR:-$HOME/.cache}")" || exit 2
trap 'rm -rf "$W"' EXIT
CAUGHT=0; BAD=0; TOTAL=0

rm -rf "$W/__pycache__"; cp "$SRC" "$W/sysattr.py"
if python3 -I -B "$HERE/test_sysattr.py" "$W/sysattr.py" >"$W/control.out" 2>&1 </dev/null; then
  echo "control: unmutated copy $(tail -1 "$W/control.out")"
else
  echo "control: FAILED - harness invalid"; tail -5 "$W/control.out"; exit 2
fi

mutant() { # ID GUARD_TEST DESCRIPTION OLD NEW
  local id="$1" guard="$2" desc="$3" n
  TOTAL=$((TOTAL + 1))
  rm -rf "$W/__pycache__"; cp "$SRC" "$W/sysattr.py"
  n="$(OLD="$4" NEW="$5" F="$W/sysattr.py" python3 -I -c '
import os; p=os.environ["F"]; s=open(p).read(); o=os.environ["OLD"]; c=s.count(o)
if c==1: open(p,"w").write(s.replace(o, os.environ["NEW"]))
print(c)')"
  if [ "$n" != 1 ]; then BAD=$((BAD + 1)); echo "$id NOT APPLIED (matches=$n) - $desc"; return; fi
  if python3 -I -B "$HERE/test_sysattr.py" "$W/sysattr.py" >"$W/$id.out" 2>&1 </dev/null; then
    BAD=$((BAD + 1)); echo "$id SURVIVED - $desc"; return
  fi
  if grep -q "^FAIL $guard:" "$W/$id.out"; then
    CAUGHT=$((CAUGHT + 1))
    echo "$id CAUGHT - $desc :: $(grep -c '^FAIL ' "$W/$id.out") failing; guard: $(grep "^FAIL $guard:" "$W/$id.out" | cut -c1-140)"
  else
    BAD=$((BAD + 1)); echo "$id FAILED FOR ANOTHER REASON - $desc :: $(grep '^FAIL ' "$W/$id.out" | head -2 | paste -sd ';' -)"
  fi
}

mutant M1 user_system_split_exact "user/system split swapped (utime <-> stime fields)" \
  'int(rest[11]), int(rest[12])' 'int(rest[12]), int(rest[11])'
mutant M2 hog_ranks_first_control "processes ranked by user time instead of system time" \
  'procs.sort(key=lambda r: (-r["system_s"], r["comm"], r["unit"]))' 'procs.sort(key=lambda r: (-r["user_s"], r["comm"], r["unit"]))'
mutant M3 exited_units_remainder "usage of units that exited inside an interval dropped" \
  'self.exited[1] += (cs - ps) - live[1]' 'self.exited[1] += 0'
mutant M4 proc_connector_fork_thread_exec "thread clones counted as process forks" \
  'if cpid == ctgid:' 'if cpid != ctgid:'
mutant M5 pid_reuse_is_a_new_process "processes keyed by PID only (PID reuse = same process)" \
  'procs[(int(d), start)]' 'procs[(int(d), 0)]'
mutant M6 host_rates_psi_softirq "kernel time without softirq (vmstat sy mismatch)" \
  'host_sys = cpu["system"] + cpu["irq"] + cpu["softirq"]' 'host_sys = cpu["system"] + cpu["irq"]'
mutant M7 self_pid_not_ranked "the analyzer's own PID ranked as a contributor" \
  'if key[0] in self.skip_pids:' 'if key[0] in self.skip_pids and False:'

echo "RESULT mutants=$TOTAL caught=$CAUGHT bad=$BAD"
[ "$BAD" -eq 0 ] && [ "$CAUGHT" -eq "$TOTAL" ]
