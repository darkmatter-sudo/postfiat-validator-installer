#!/usr/bin/env bash
# Mutation check for the ISOLATED_NS code in pft-sockwatch.sh: each mutant is a copy of the tool with one literal
# replacement (the text must occur exactly once; the changed line is printed); tests/run-tests.sh runs against it
# (SW_UNDER_TEST, SKIP_PROMTOOL=1) and must FAIL (mutant killed). A control run of the unmodified copy must pass.
# Ends with "MUTANTS killed=K total=N control=ok|FAIL"; exit 0 only if every mutant is killed and the control passes.
#   bash sockwatch/tests/mutants.sh             (DRY=1: generate and print the mutants, run nothing)
# shellcheck disable=SC2016 # mutant texts are literal source text
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
export TMPDIR="${TMPDIR:-$HOME/.cache}"
mkdir -p "$TMPDIR"
M="$(mktemp -d -p "$TMPDIR" sockwatch-mut.XXXXXX)"
trap 'rm -rf "$M"' EXIT
SRC="$(cat "$HERE/pft-sockwatch.sh")"
# triples: name, literal text in pft-sockwatch.sh, replacement
MUTANTS=(
  any-interface-is-isolated
  '[ "$ifs" = lo ]'
  '[ -n "$ifs" ]'
  unreadable-list-is-isolated
  '"$PROC/$1/net/dev" 2>/dev/null)" || return 1'
  '"$PROC/$1/net/dev" 2>/dev/null)" || return 0'
  default-watch
  'ISOLATED_NS="$(conf_get ISOLATED_NS skip)"'
  'ISOLATED_NS="$(conf_get ISOLATED_NS watch)"'
  no-config-validation
  'skip|watch) ;; *) die "bad ISOLATED_NS (skip|watch)" ;;'
  '*) ;;'
  skipped-rows-still-compared
  'ns_isolated "$pid"; then'
  'ns_isolated "$pid"; then raw="$raw"$'"'"'\n'"'"'"$rows";'
  baseline-not-filtered
  '($b.listeners | map(live($sk))) as $blist'
  '($b.listeners) as $blist'
  skipped-stored-in-baseline
  'new="$("$JQ" -S '"'"'del(.skipped)'"'"' <<<"$cur")"'
  'new="$("$JQ" -S . <<<"$cur")"'
  metric-always-0
  '$("$JQ" '"'"'.isolated_ns_skipped | length'"'"' <<<"$1")'
  '0'
  no-info-line
  '"$JQ" -r '"'"'.isolated_ns_skipped[] | "INFO'
  '"$JQ" -r '"'"'empty | "INFO'
)
run_suite() { SW_UNDER_TEST="$1" SKIP_PROMTOOL=1 bash "$HERE/tests/run-tests.sh" > "$2" 2>&1; }
cp "$HERE/pft-sockwatch.sh" "$M/control.sh"
control=ok
if [ "${DRY:-0}" != 1 ]; then
  run_suite "$M/control.sh" "$M/control.out" || control=FAIL
  echo "CONTROL unmodified copy: $control ($(grep -E '^RESULT' "$M/control.out"))"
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
    echo "  SURVIVED ($(grep -E '^RESULT' "$M/$name.out"))"
  else
    killed=$((killed + 1))
    echo "  killed ($(grep -E '^RESULT' "$M/$name.out"); first: $(grep -m1 'CHECK FAIL' "$M/$name.out" | cut -c12-))"
  fi
done
[ "${DRY:-0}" != 1 ] || { echo "DRY: $total mutants generated, none run"; exit 0; }
echo "MUTANTS killed=$killed total=$total control=$control"
[ "$killed" = "$total" ] && [ "$control" = ok ]
