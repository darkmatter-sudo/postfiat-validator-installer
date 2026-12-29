#!/usr/bin/env bash
# Edge-case table for postfiatd PR #45 (--force_ledger_present_range strict parse).
# Uses the PR's own offline probe: --standalone + --trap_tx_hash 0 stops the process
# after argument validation, before any listener opens. Run inside a --network none container.
# Usage: cases45.sh <postfiatd-binary> <base|head>
# Output: one TSV row per case: label, value, expected, observed, rc, OK/MISMATCH.
# Exit 0 only when every observed class matches the expectation for <label>.
set -uo pipefail
BIN=${1:?postfiatd binary}; LABEL=${2:?base|head}
case "$LABEL" in base|head) ;; *) echo "label must be base or head" >&2; exit 2 ;; esac
for t in timeout mktemp grep; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
[ -x "$BIN" ] || { echo "not executable: $BIN" >&2; exit 2; }

# value | expected on base (std::stoi, empty parts skipped) | expected on head (from_chars uint32)
# ACCEPT = reached the later trap guard; REJECT = range error message.
CASES=(
  '1,2|ACCEPT|ACCEPT'
  '1junk,2|ACCEPT|REJECT'
  '-1,-1|ACCEPT|REJECT'
  '1,,2|ACCEPT|REJECT'
  '1,|REJECT|REJECT'
  ',2|REJECT|REJECT'
  ' 1 , 2 |ACCEPT|ACCEPT'
  '+1,2|ACCEPT|REJECT'
  '0x10,20|ACCEPT|REJECT'
  '1e3,2000|ACCEPT|REJECT'
  '|REJECT|REJECT'
  ',|REJECT|REJECT'
  '1,2,3|REJECT|REJECT'
  '2,1|REJECT|REJECT'
  '0,0|ACCEPT|ACCEPT'
  '-0,0|ACCEPT|REJECT'
  '4294967295,4294967295|REJECT|ACCEPT'
  '4294967296,4294967296|REJECT|REJECT'
  $'1\t,2|ACCEPT|ACCEPT'
)

dir=$(mktemp -d /tmp/pr45-cases.XXXXXX)
trap 'rm -rf "$dir"' EXIT
printf '[database_path]\n%s/db\n\n[node_db]\ntype=NuDB\npath=%s/db\n' "$dir" "$dir" > "$dir/postfiatd.cfg"

printf 'label\tvalue\texpected\tobserved\trc\tresult\n'
mism=0
for c in "${CASES[@]}"; do
  IFS='|' read -r value exp_base exp_head <<<"$c"
  exp=$exp_base; [ "$LABEL" = head ] && exp=$exp_head
  out=$(timeout -k 10 20 "$BIN" --conf "$dir/postfiatd.cfg" --standalone \
        --force_ledger_present_range "$value" --trap_tx_hash 0 2>&1)
  rc=$?
  if grep -q "invalid 'force_ledger_present_range' parameter" <<<"$out"; then obs=REJECT
  elif grep -q 'Cannot use trap option without replay option' <<<"$out"; then obs=ACCEPT
  else obs=OTHER; fi
  res=OK; [ "$obs" = "$exp" ] || { res=MISMATCH; mism=$((mism + 1)); }
  printf '%s\t[%s]\t%s\t%s\t%s\t%s\n' "$LABEL" "${value//$'\t'/\\t}" "$exp" "$obs" "$rc" "$res"
  [ "$obs" = OTHER ] && printf '  output: %s\n' "$(head -c 400 <<<"$out" | tr '\n' ' ')"
done
echo "SUMMARY label=$LABEL cases=${#CASES[@]} mismatches=$mism"
[ "$mism" -eq 0 ]
