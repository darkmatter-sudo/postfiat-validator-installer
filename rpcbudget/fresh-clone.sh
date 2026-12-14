#!/usr/bin/env bash
# rpcbudget fresh public clone replay: clone the public repo anonymously at PIN, print the
# sha256 of the code and data, run shellcheck/ruff/unit tests, then re-run the analyzer
# offline on every committed request log + balance log and `cmp` each output with the
# committed one (summaries, what-if, ladder table, budget table). Network is used only
# for the clone. Prints one CHECK line per check and ends with fails=N.
# usage: fresh-clone.sh PIN [REPO_URL]
set -uo pipefail
pin=${1:?pin sha}
url=${2:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}
for t in git python3 sha256sum cmp shellcheck ruff mktemp; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
fails=0
check() { local name=$1; shift; if "$@"; then echo "CHECK PASS $name"; else echo "CHECK FAIL $name"; fails=$((fails + 1)); fi; }
w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
echo "FRESH_CLONE_START $(date -u +%FT%TZ) url=$url pin=$pin"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" "$w/repo" || { echo "CHECK FAIL clone"; exit 1; }
cd "$w/repo" || exit 1
git -c advice.detachedHead=false checkout -q "$pin" || { echo "CHECK FAIL checkout"; exit 1; }
echo "HEAD $(git rev-parse HEAD) $(git log -1 --format=%cI)"
check head-is-pin test "$(git rev-parse HEAD)" = "$(git rev-parse "$pin^{commit}")"
cd rpcbudget || exit 1
echo "--- sha256"
find . -type f \( -name '*.py' -o -name '*.sh' -o -name '*.jsonl' -o -name '*.json' -o -name '*.md' -o -name '*.pcap' \) \
  -not -path './logs/*' | LC_ALL=C sort | xargs sha256sum
echo "--- lint and tests"
check shellcheck shellcheck ./*.sh
check ruff ruff check --no-cache .
check unittest python3 -I -m unittest discover -s tests
echo "--- offline replay (cmp against the committed outputs)"
o="$w/out"; mkdir -p "$o"
for req in data/*.requests.jsonl; do
  b=$(basename "$req" .requests.jsonl)
  label=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["label"])' "data/$b.summary.json")
  args=(summarize "$req" --label "$label")
  [[ -f data/$b.balance.log ]] && args+=(--samples "data/$b.balance.log")
  python3 -I rpcbudget.py "${args[@]}" > "$o/$b.summary.json"
  check "summary $b" cmp "$o/$b.summary.json" "data/$b.summary.json"
  if [[ -f data/$b.whatif.json ]]; then
    python3 -I rpcbudget.py whatif "$req" --samples "data/$b.balance.log" > "$o/$b.whatif.json"
    check "whatif $b" cmp "$o/$b.whatif.json" "data/$b.whatif.json"
  fi
done
if [[ -f data/ladder-table.md ]]; then
  python3 -I rpcbudget.py ladder data/ladder > "$o/ladder-table.md"
  check "ladder table" cmp "$o/ladder-table.md" data/ladder-table.md
fi
if [[ -f data/budget-table.md ]]; then
  mapfile -t sums < data/budget-inputs.txt
  python3 -I rpcbudget.py budget "${sums[@]}" > "$o/budget-table.md"
  check "budget table" cmp "$o/budget-table.md" data/budget-table.md
fi
echo "FRESH_CLONE_END $(date -u +%FT%TZ) fails=$fails"
[[ $fails -eq 0 ]]
