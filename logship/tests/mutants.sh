#!/usr/bin/env bash
# Mutation check for the pft-sockwatch allowlist drop-in code in pft-logship.sh (apply writes it only when it differs,
# rollback removes it): each mutant is a copy of the script with one literal replacement (the text must occur exactly
# once; the changed line is printed); tests/run-tests.sh runs against it (PFT_LS_SCRIPT) and must FAIL (killed).
# A control run of the unmodified copy must pass.
# Ends with "MUTANTS killed=K total=N control=ok|FAIL"; exit 0 only if every mutant is killed and the control passes.
#   bash logship/tests/mutants.sh     (DRY=1: generate and print the mutants, run nothing; TMPDIR must allow exec)
# shellcheck disable=SC2016 # mutant texts are literal source text
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
export TMPDIR="${TMPDIR:-$HOME/.cache}"
mkdir -p "$TMPDIR"
M="$(mktemp -d -p "$TMPDIR" logship-mut.XXXXXX)"
trap 'rm -rf "$M"' EXIT
SRC="$(cat "$HERE/pft-logship.sh")"
# triples: name, literal text in pft-logship.sh, replacement
MUTANTS=(
  apply-skips-dropin
  'put_changed "$SW_DROPIN" 644 "$(render_sockwatch_dropin)" ||'
  'true ||'
  apply-always-rewrites
  'then echo "= $1 unchanged"; return 0; fi'
  'then :; fi'
  unchanged-ignores-mode
  '[ "$(stat -c %a "$R$1")" = "$2" ]'
  'true'
  unchanged-ignores-content
  '&& cmp -s "$R$1" <(printf '"'"'%s\n'"'"' "$3")'
  '&& true'
  rollback-keeps-dropin
  'run rm -f "$R$SW_DROPIN"'
  ':'
  dropin-rule-too-wide
  'outbound tcp $PORT curl'
  'outbound tcp $PORT *'
)
run_suite() { PFT_LS_SCRIPT="$1" bash "$HERE/tests/run-tests.sh" > "$2" 2>&1; }
# the copies live in $M: point the bridge source at the real file (apply --dry-run tests need it)
export PFT_LS_DL_SRC="$HERE/pft-logship-dockerlog.py"
cp "$HERE/pft-logship.sh" "$M/control.sh"
control=ok
if [ "${DRY:-0}" != 1 ]; then
  run_suite "$M/control.sh" "$M/control.out" || control=FAIL
  echo "CONTROL unmodified copy: $control ($(tail -1 "$M/control.out"))"
fi
killed=0; total=0
for ((i = 0; i < ${#MUTANTS[@]}; i += 3)); do
  name="${MUTANTS[i]}"; old="${MUTANTS[i + 1]}"; new="${MUTANTS[i + 2]}"
  total=$((total + 1))
  rest="${SRC//"$old"/}"; n=$(( (${#SRC} - ${#rest}) / ${#old} ))
  if [ "$n" != 1 ]; then echo "MUTANT $name: text found $n times, must be exactly once (FAIL)"; continue; fi
  printf '%s\n' "${SRC/"$old"/"$new"}" > "$M/$name.sh"
  echo "MUTANT $name: $(diff "$M/control.sh" "$M/$name.sh" | grep -c '^>') line(s) changed, bash -n $(bash -n "$M/$name.sh" 2>/dev/null && echo ok || echo FAIL):"
  diff "$M/control.sh" "$M/$name.sh" | sed -n 's/^> \{1,\}/    + /p'
  [ "${DRY:-0}" != 1 ] || continue
  if run_suite "$M/$name.sh" "$M/$name.out"; then
    echo "  SURVIVED ($(tail -1 "$M/$name.out"))"
  else
    killed=$((killed + 1))
    echo "  killed ($(tail -1 "$M/$name.out"); first: $(grep -m1 '^FAIL - ' "$M/$name.out" | cut -c8- | cut -c1-100))"
  fi
done
[ "${DRY:-0}" != 1 ] || { echo "DRY: $total mutants generated, none run"; exit 0; }
echo "MUTANTS killed=$killed total=$total control=$control"
[ "$killed" = "$total" ] && [ "$control" = ok ]
