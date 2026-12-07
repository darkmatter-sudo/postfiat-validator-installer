#!/usr/bin/env bash
# Recorded anonymous fresh public clone of darkmatter-sudo/postfiat-validator-installer at a
# pinned commit X for the PR #510 real-capture review (task_59e3):
#   a. clone, checkout the pin, sha256sum -c SHA256SUMS, syntax checks
#   b. offline re-audit of the COMMITTED captures and mutation pairs with the PR head's
#      scripts/rpc-upgrade-audit (anonymous postfiatl1v2 clone at the head pin, --network none):
#      every verdict must equal the one recorded in 01-review-run.log
#   c. full rerun of the cloned review-run.sh (fresh builds, fresh devnets) -> fails=0
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
PIN=$1
HEAD_SHA=fcd1c9f939f12c836597df116cc12d74f6adfaf9
DIR=logs/postfiatl1v2-pr510-realcapture
WORK=$(mktemp -d "$HOME/.cache/pr510fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
# prefix_ok LINE PREFIX: LINE starts with PREFIX and ends with " ok" (a function, so check() can call it)
prefix_ok() { [[ "$1" == "$2"*" ok" ]]; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
echo "# task_59e3 fresh public clone start $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
echo "## a. clone at the pin"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo
cd repo || exit 2
x git -c advice.detachedHead=false checkout -q "$PIN"
check "HEAD = pin $PIN" [ "$(git rev-parse HEAD)" = "$PIN" ]
x git log -1 --format='%H parent=%P %cI %s'
x git ls-tree -r --name-only HEAD -- "$DIR"
cd "$DIR" || exit 2
x sha256sum -c --quiet SHA256SUMS
echo "# $(wc -l < SHA256SUMS) files listed in SHA256SUMS; key scripts:"
x sha256sum review-run.sh devnet.sh capture.py probes.py tipwait.py capdiff.py mutate.py l1v2-cargo.sh fresh-clone.sh
for f in review-run.sh devnet.sh l1v2-cargo.sh fresh-clone.sh; do x bash -n "$f"; done
x python3 -I -c 'import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]' capture.py probes.py tipwait.py capdiff.py mutate.py

echo "## b. offline re-audit of the committed captures (PR head $HEAD_SHA)"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/l1"
x git -C "$WORK/l1" fetch -q origin pull/510/head
x git -C "$WORK/l1" -c advice.detachedHead=false checkout -q "$HEAD_SHA"
check "postfiatl1v2 HEAD = $HEAD_SHA" [ "$(git -C "$WORK/l1" rev-parse HEAD)" = "$HEAD_SHA" ]
AUD=(docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1
     -v "$WORK/l1:/src:ro" -v "$PWD:/e:ro" -w /e python:3.12-slim python3 /src/scripts/rpc-upgrade-audit)
# reaudit NAME BASELINE CANDIDATE: the verdict must equal the recorded one (log line "CHECK ok   NAME ...")
reaudit() {
  local name=$1 out rc rec
  out=$("${AUD[@]}" "$2" "$3"); rc=$?
  printf '$ [--network none] scripts/rpc-upgrade-audit %s %s\n%s\n# exit=%s\n' "$2" "$3" "$out" "$rc"
  rec=$(grep -m1 "^CHECK ok   $name " 01-review-run.log)
  local got_code got_path
  got_code=$(printf '%s' "$out" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["code"])' 2>/dev/null)
  got_path=$(printf '%s' "$out" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["path"])' 2>/dev/null)
  check "$name re-audit == recorded ($rec)" [ "$rec" = "CHECK ok   $name exit=$rc code=$got_code path=$got_path" ]
}
reaudit same-release-h1-to-h2 captures/base-h1.json captures/base-h2.json
reaudit same-release-h2-to-h1 captures/base-h2.json captures/base-h1.json
reaudit same-release-h1-to-h1 captures/base-h1.json captures/base-h1.json
reaudit cross-revision-old-to-base captures/old-main.json captures/old-state-on-base.json
reaudit cross-revision-base-to-old captures/old-state-on-base.json captures/old-main.json
for d in mutations/*/; do
  name=$(basename "$d")
  out=$("${AUD[@]}" "${d}baseline.json" "${d}candidate.json"); rc=$?
  printf '$ [--network none] scripts/rpc-upgrade-audit %sbaseline.json %scandidate.json\n%s\n# exit=%s\n' "$d" "$d" "$out" "$rc"
  rec=$(grep -m1 "^CASE $name " 01-review-run.log)
  code=$(printf '%s' "$out" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["code"])')
  path=$(printf '%s' "$out" | python3 -I -c 'import json,sys; print(repr(json.load(sys.stdin)["path"]))')
  check "$name re-audit matches recorded CASE line ($rec)" prefix_ok "$rec" "CASE $name exit=$rc code=$code path=$path "
done

echo "## c. full rerun of the cloned review-run.sh"
mkdir -p "$WORK/rerun-pub"
bash ./review-run.sh "$WORK/rerun-pub" 2>&1 | tee "$WORK/rerun.log" | sed 's/^/rerun| /'
rc=${PIPESTATUS[0]}; echo "# rerun exit=$rc"
check "rerun ends fails=0" grep -q '^# task_59e3 review run end .* fails=0$' "$WORK/rerun.log"
cd / && rm -rf "$WORK"
echo "# task_59e3 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
