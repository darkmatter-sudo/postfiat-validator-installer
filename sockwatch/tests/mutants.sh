#!/usr/bin/env bash
# Mutation check for the ISOLATED_NS, ownerless-outbound re-sample and allowlist drop-in (ALLOW_D) code in pft-sockwatch.sh: each mutant is a copy of the tool with one literal
# replacement (the text must occur exactly once; the changed line is printed); tests/run-tests.sh runs against it
# (SW_UNDER_TEST, SKIP_PROMTOOL=1) and must FAIL (mutant killed). A control run of the unmodified copy must pass.
# Ends with "MUTANTS killed=K total=N control=ok|FAIL"; exit 0 only if every mutant is killed and the control passes.
#   bash sockwatch/tests/mutants.sh             (DRY=1: generate and print the mutants, run nothing;
#                                                ONLY=REGEX: only the mutants whose name matches, e.g. ONLY='^dropin-')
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
  'new="$("$JQ" -S '"'"'del(.skipped, .flows, .nspid)'"'"' <<<"$cur")"'
  'new="$("$JQ" -S '"'"'del(.flows, .nspid)'"'"' <<<"$cur")"'
  metric-always-0
  '$("$JQ" '"'"'.isolated_ns_skipped | length'"'"' <<<"$1")'
  '0'
  no-info-line
  '"$JQ" -r '"'"'.isolated_ns_skipped[] | "INFO'
  '"$JQ" -r '"'"'empty | "INFO'
  # ownerless-outbound re-sample (OUTBOUND_RESAMPLE_SECS)
  resample-never-runs
  'if [ "$RESAMPLE_SECS" = 0 ] || [ "$cand" = "[]" ]; then'
  'if true; then'
  no-wait-before-resample
  '"$SLEEP" "$RESAMPLE_SECS"'
  ':'
  owned-rows-resampled
  'flows: ([$out[] | select(.[5] == "-")'
  'flows: ([$out[] | select(true)'
  baselined-ownerless-resampled
  '| [.flows[] | select("\(.ns)|\(.port)|-" as $k | any($bo[]; . == $k) | not)]'
  '| [.flows[]]'
  flow-key-without-address
  'l["port"], r["addr"], r["port"]'
  'l["port"], "", r["port"]'
  owned-resample-row-not-counted
  '| select(.[0] == "E") | "\(.[1])|\(.[6])"'
  '| select(.[0] == "E" and .[5] == "-") | "\(.[1])|\(.[6])"'
  class-dropped-on-partial-vanish
  '| map(select(.k as $k | ([$all[] | select(. == $k)] | length) == ([$gk[] | select(. == $k)] | length)))) as $drop'
  ') as $drop'
  resample-failure-fails-open
  'then now="$now$rows"$'"'"'\n'"'"'; else failed="$failed$ns"$'"'"'\n'"'"'; fi'
  'then now="$now$rows"$'"'"'\n'"'"'; else :; fi'
  no-knob-validation
  'then die "bad OUTBOUND_RESAMPLE_SECS (0-30)"; fi'
  'then :; fi'
  transient-metric-always-0
  '$("$JQ" '"'"'[.transient_outbound_dropped[].flows] | add // 0'"'"' <<<"$1")'
  '0'
  flows-stored-in-baseline
  'new="$("$JQ" -S '"'"'del(.skipped, .flows, .nspid)'"'"' <<<"$cur")"'
  'new="$("$JQ" -S '"'"'del(.skipped)'"'"' <<<"$cur")"'
  dropped-port-not-redacted
  '.findings |= red | .transient_outbound_dropped |= red'
  '.findings |= red'
  # allowlist drop-ins (ALLOW_D/*.allow)
  dropin-dir-not-read
  'list="$(allow_dropins)" || exit 2'
  'list="" || exit 2'
  dropin-any-suffix
  'for f in "$ALLOW_D"/*.allow; do'
  'for f in "$ALLOW_D"/*; do'
  dropin-no-file-owner-check
  'owned_ok "$f" || die'
  'true || die'
  dropin-symlink-allowed
  '{ [ -f "$f" ] && [ ! -L "$f" ]; } || die'
  'true || die'
  dropin-no-dir-owner-check
  'owned_ok "$ALLOW_D" || die'
  'true || die'
  dropin-missing-dir-is-error
  '[ -e "$ALLOW_D" ] || [ -L "$ALLOW_D" ] || return 0'
  '[ -e "$ALLOW_D" ] || [ -L "$ALLOW_D" ] || true'
  dropin-error-without-file
  'printf "%s:%d: %s\n", file, FNR, msg'
  'printf "%s:%d: %s\n", "allowlist", FNR, msg'
  dropin-main-allowlist-dropped
  '[ ! -f "$ALLOW" ] || files+=("$ALLOW")'
  'true'
  dropin-no-info-line
  '[ -z "$dropins" ] || echo "INFO allowlist'
  'true || echo "INFO allowlist'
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
  [[ "$name" =~ ${ONLY:-.} ]] || continue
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
