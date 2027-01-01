#!/usr/bin/env bash
# Recorded baseline summary over the committed JSONL (run from anywhere; works in the repo root).
# Prints the sha256/line count of each input, then every command before its output, and "exit=N" after it.
#   consensus/record-summary.sh [FILE ...]     default: consensus/logs/baseline-validator.jsonl + baseline-sentry.jsonl
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
files=("$@")
[ ${#files[@]} -gt 0 ] || files=(consensus/logs/baseline-validator.jsonl consensus/logs/baseline-sentry.jsonl)
fails=0
run() {
  echo "\$ $*"
  "$@"
  local rc=$?
  echo "exit=$rc"
  [ "$rc" -eq 0 ] || fails=$((fails + 1))
}
echo "# consensus baseline summary, recorded $(date -u +%FT%TZ), HEAD $(git rev-parse HEAD 2>/dev/null || echo none)"
for f in consensus/sampler.py consensus/baseline_margin.py "${files[@]}"; do
  if [ ! -f "$f" ]; then echo "# $f MISSING"; fails=$((fails + 1)); continue; fi
  echo "# $f sha256 $(sha256sum "$f" | cut -d' ' -f1) lines $(wc -l < "$f")"
done
run python3 -I consensus/sampler.py summarize "${files[@]}"
run python3 -I consensus/sampler.py summarize --json "${files[@]}"
run python3 -I consensus/baseline_margin.py "${files[@]}"
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
