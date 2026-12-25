#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #892 (kwandoletcher, "nav-credit-spread: price the risk
# that a NAVCoin's venues fail"): a new read-only stdlib tool tools/nav-credit-spread/ (quote from a saved Deribit/
# Coinbase snapshot, November 2022 FTT/BNB replay from replay/inputs.csv.gz), its 20 unit tests, one CI line, 2 docs rows.
# Scope: offline only. No keys, no live market-data fetch (quote runs use the PR's saved fixture snapshot; replay uses
# the committed inputs; --refetch is not run). Live postfiatd containers are only read (docker inspect), never exec'd.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir>
#   <postfiatl1v2 clone>  any clone of postfiatorg/postfiatl1v2 (missing pinned commits are fetched)
#   <scratch dir>         new or empty dir; one private clone per tree is made there ($1 is never modified)
# Env: STEPS="1 2 3 4 5 6" (default), MUTANTS="all" (dev only: e.g. "G01 F02").
# Network: step 1 alone uses it (git ls-remote/fetch, GitHub API read). Everything else runs in throwaway
# python:3.12-slim containers with --network none (CI uses Python 3.12 for this job), trees mounted read-only.
# Trees: base = 81ce9a9f (PR base), head = 0f050e7e (PR head), merge = main (ls-remote at run time) + head
#   (git merge --no-ff), mut = head + one mutants.py mutant at a time (restored from git before each).
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0. One EDGE line per edge case, one
# CMP line per replay field, one MUTANT_RESULT line per mutant.
set -uo pipefail
export TZ=UTC LC_ALL=C

BASE=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # PR #892 base (card pin)
HEAD_=0f050e7e32cf53f6e0684388b2f76f7498cf5966  # PR #892 head (card pin)
UP=https://github.com/postfiatorg/postfiatl1v2.git
PYIMG=python:3.12-slim
T=tools/nav-credit-spread
HERE=$(cd "$(dirname "$0")" && pwd)
STEPS=${STEPS:-1 2 3 4 5 6}
MUTANTS=${MUTANTS:-all}
PR_FILES=".github/workflows/product-security-ci.yml docs/navcoins/references.md docs/start/repo-map.md
$T/README.md $T/examples/a666-epoch-8.json $T/examples/b24.json $T/examples/binance-basis.json
$T/fixtures/snapshot-20261225.json $T/methodology.json $T/nav_credit_spread.py $T/replay/inputs.csv.gz
$T/replay/output.txt $T/replay/results.json $T/test_nav_credit_spread.py"
# Expected mutant outcomes, fixed from the dev run before this script was frozen (README "Mutants").
SURVIVE="G01 G03 G06 G07 G08 G12 G13 F07 F09 F10 R02 R03 R04"

[ $# -eq 2 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir>" >&2; exit 2; }
for tool in git docker python3 curl jq sha256sum grep awk sed sort diff wc cmp timeout; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" && SCR=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "scratch dir not empty" >&2; exit 2; }
OUT=$SCR/out
mkdir -p "$OUT"

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
want() { grep -qw "$1" <<<" $STEPS "; }
step() { echo; echo "## $*  ($(date -u +%FT%TZ))"; }
tree() { echo "$SCR/$1"; }
py_c() { # <tree> <cmd> : sh -c <cmd> in the tool dir of <tree> (if present), offline, tree read-only, /out writable
  docker run --rm --network none --memory 2g --cpus 2 --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e PYTHONDONTWRITEBYTECODE=1 -v "$(tree "$1"):/src:ro" -v "$HERE:/r:ro" -v "$OUT:/out" -w /src "$PYIMG" \
    timeout 900 sh -c "cd /src/$T 2>/dev/null; $2"
}
live_nodes() { # read-only: name, state, start time of local postfiatd containers (no exec)
  docker ps -a --filter name=postfiatd --format '{{.Names}}' | sort | while read -r c; do
    docker inspect -f '{{.Name}} {{.State.Status}} {{.State.StartedAt}} restarts={{.RestartCount}}' "$c"
  done
}
clone_tree() { # <name> <commit>
  git clone -q --no-checkout "$REPO" "$(tree "$1")" &&
    { git -C "$(tree "$1")" cat-file -e "$2^{commit}" 2>/dev/null || git -C "$(tree "$1")" fetch -q "$UP" "$2" pull/892/head; } &&
    git -C "$(tree "$1")" checkout -q --detach "$2"
}
ut() { # <tree> <dir> <module> <log> : "ran=N result=OK|FAILED..." from python -m unittest (CI's command)
  py_c "$1" "cd /src/$2 && python -m unittest $3" >"$4" 2>&1
  echo "ran=$(grep -oE '^Ran [0-9]+' "$4" | awk '{print $2}') result=$(grep -E '^(OK|FAILED)' "$4" | tail -1 | tr ' ' _)"
}
cite() { # <commit> <file> <line> <expected substring> : print the pinned line, grade it
  local got; got=$(git -C "$(tree head)" show "$1:$2" | sed -n "$3p")
  echo "CITE ${1:0:8}:$2:$3: $got"
  grep -qF -- "$4" <<<"$got"
}

BEFORE=$(live_nodes)
echo "# pr892 review-run.sh start $(date -u +%FT%TZ)"
echo "SCRIPT_SHA256 $(sha256sum "$0" | cut -c1-64)"
for f in read_replay.py quote_check.py edge.py mutants.py; do echo "FILE_SHA256 $f $(sha256sum "$HERE/$f" | cut -c1-64)"; done
if git -C "$HERE" rev-parse --git-dir >/dev/null 2>&1; then
  echo "REVIEW_COMMIT $(git -C "$HERE" log -1 --format='%H %cI' -- .)"
  echo "REVIEW_DIRTY $(git -C "$HERE" status --porcelain -- . | grep -vc '^?? logs/')"
fi
echo "IMAGE $PYIMG $(docker image inspect "$PYIMG" --format '{{index .RepoDigests 0}}' 2>/dev/null) python=$(docker run --rm --network none "$PYIMG" python -V 2>&1)"
echo "LIVE_BEFORE $BEFORE" | tr '\n' ' '; echo

if want 1; then
  step "1 pins, scope, mergeability (network)"
  LS=$(git ls-remote "$UP" refs/heads/main refs/pull/892/head); awk '{print "LS_REMOTE " $0}' <<<"$LS"
  MAIN=$(awk '$2 == "refs/heads/main" {print $1}' <<<"$LS")
  check "$([ "$(awk '$2 == "refs/pull/892/head" {print $1}' <<<"$LS")" = "$HEAD_" ]; echo $?)" "PR head still $HEAD_"
  curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/892 >"$OUT/pr.json"
  jq -r '"PR state=\(.state) merged=\(.merged) mergeable=\(.mergeable) mergeable_state=\(.mergeable_state) head=\(.head.sha) base_ref=\(.base.ref) base=\(.base.sha) changed_files=\(.changed_files) additions=\(.additions) deletions=\(.deletions) author=\(.user.login)"' "$OUT/pr.json"
  curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/892/reviews | jq -r '"PR_REVIEWS count=\(length) \([.[] | "\(.user.login):\(.state)"] | join(" "))"'
  check "$(jq -e '.state == "open" and .head.sha == "'"$HEAD_"'" and .base.sha == "'"$BASE"'"' "$OUT/pr.json" >/dev/null; echo $?)" "PR open, head and base match the card pins"
  for t in "base $BASE" "head $HEAD_" "merge $MAIN" "mut $HEAD_"; do
    # shellcheck disable=SC2086
    clone_tree $t || check 1 "clone $t"
  done
  git -C "$(tree merge)" fetch -q "$UP" pull/892/head 2>/dev/null
  echo "\$ git merge --no-ff --no-edit $HEAD_   (into main ${MAIN:0:8})"
  git -C "$(tree merge)" -c user.name=review -c user.email=review@invalid merge --no-ff --no-edit "$HEAD_" 2>&1 | sed 's/^/MERGE /'
  check "$([ -z "$(git -C "$(tree merge)" diff --name-only --diff-filter=U)" ] && ! git -C "$(tree merge)" rev-parse -q --verify MERGE_HEAD >/dev/null; echo $?)" "head merges into main ${MAIN:0:8} without conflicts"
  echo "TREES main=$MAIN merge_base(main,head)=$(git -C "$(tree merge)" merge-base HEAD^1 HEAD^2)"
  echo "MAIN_SINCE_BASE commits=$(git -C "$(tree merge)" rev-list --count "$BASE..HEAD^1")"
  git -C "$(tree head)" diff --stat "$BASE" "$HEAD_" | sed 's/^/SCOPE /'
  check "$([ "$(git -C "$(tree head)" diff --name-only "$BASE" "$HEAD_" | paste -sd' ')" = "$(tr '\n' ' ' <<<"$PR_FILES" | sed 's/ $//')" ]; echo $?)" "PR changes exactly the 14 listed files"
  check "$(git -C "$(tree merge)" diff --quiet "HEAD^2" HEAD -- "$T"; echo $?)" "merge tree's $T is byte-identical to the head's"
fi

if want 2; then
  step "2 unit tests at base, head, merge (CI's commands); replay and fixture quotes, byte-for-byte"
  declare -A R
  for t in base head merge; do
    R[$t,watch]=$(ut "$t" tools/nav-proof-watch test_nav_proof_watch "$OUT/ut-watch-$t.log")
    if git -C "$(tree "$t")" cat-file -e "HEAD:$T/test_nav_credit_spread.py" 2>/dev/null; then
      R[$t,spread]=$(ut "$t" "$T" test_nav_credit_spread "$OUT/ut-spread-$t.log")
    else
      R[$t,spread]="absent ($T not in the tree)"
    fi
    echo "UNITTEST $t nav-proof-watch ${R[$t,watch]} | nav-credit-spread ${R[$t,spread]}"
  done
  grep -E '^(FAIL|ERROR):' "$OUT"/ut-*.log | sed 's/^/UNITTEST_FAIL /'
  check "$([ "${R[base,spread]:0:6}" = absent ] && [ "${R[head,spread]}" = "ran=20 result=OK" ] && [ "${R[merge,spread]}" = "ran=20 result=OK" ]; echo $?)" "nav-credit-spread: absent at base, 20 tests OK at head and merge"
  check "$([ "${R[base,watch]}" = "${R[head,watch]}" ] && [ "${R[head,watch]}" = "${R[merge,watch]}" ] && grep -q 'result=OK' <<<"${R[base,watch]}"; echo $?)" "CI neighbour nav-proof-watch: same count, OK at base, head, merge (${R[base,watch]})"
  sed -n '/^Ran /,$p' "$OUT/ut-spread-head.log" | sed 's/^/UT_HEAD /'
  CI=$(git -C "$(tree head)" show "$HEAD_:.github/workflows/product-security-ci.yml" | grep -n 'nav-credit-spread')
  echo "CI_LINE $CI"
  check "$(grep -qF '(cd tools/nav-credit-spread && python -m unittest test_nav_credit_spread)' <<<"$CI"; echo $?)" "CI runs the new tests (head)"
  for t in head merge; do
    for run in a b; do
      py_c "$t" "python nav_credit_spread.py replay --out /out/results-$t-$run.json" >"$OUT/replay-$t-$run.txt" 2>&1
      echo "REPLAY $t run=$run rc=$? stdout_sha256=$(sha256sum <"$OUT/replay-$t-$run.txt" | cut -c1-64) results_sha256=$(sha256sum <"$OUT/results-$t-$run.json" | cut -c1-64)"
    done
  done
  git -C "$(tree head)" show "$HEAD_:$T/replay/output.txt" >"$OUT/committed-output.txt"
  git -C "$(tree head)" show "$HEAD_:$T/replay/results.json" >"$OUT/committed-results.json"
  git -C "$(tree head)" show "$HEAD_:$T/replay/inputs.csv.gz" >"$OUT/committed-inputs.csv.gz"
  echo "COMMITTED output.txt=$(sha256sum <"$OUT/committed-output.txt" | cut -c1-64) results.json=$(sha256sum <"$OUT/committed-results.json" | cut -c1-64) inputs.csv.gz=$(sha256sum <"$OUT/committed-inputs.csv.gz" | cut -c1-64) inputs_csv=$(gzip -dc "$OUT/committed-inputs.csv.gz" | sha256sum | cut -c1-64)"
  ok=0
  for t in head merge; do for run in a b; do
    cmp -s "$OUT/replay-$t-$run.txt" "$OUT/committed-output.txt" || { ok=1; diff "$OUT/committed-output.txt" "$OUT/replay-$t-$run.txt" | head -20 | sed "s/^/REPLAY_DIFF $t-$run /"; }
    cmp -s "$OUT/results-$t-$run.json" "$OUT/committed-results.json" || { ok=1; echo "REPLAY_DIFF $t-$run results.json differs"; }
  done; done
  check $ok "replay stdout and --out JSON at head and merge, run twice each, are byte-identical to the committed replay/output.txt and replay/results.json"
  check "$(grep -q 'Inputs a1381234fe353630' "$OUT/committed-output.txt" && [ "$(gzip -dc "$OUT/committed-inputs.csv.gz" | sha256sum | cut -c1-16)" = a1381234fe353630 ]; echo $?)" "output.txt's 'Inputs a1381234fe353630' is the SHA-256 of the decompressed committed inputs"
  for e in a666-epoch-8 binance-basis b24; do
    for run in a b; do
      py_c head "python nav_credit_spread.py quote examples/$e.json --snapshot fixtures/snapshot-20261225.json" >"$OUT/quote-$e-$run.txt" 2>&1
      py_c head "python nav_credit_spread.py quote examples/$e.json --snapshot fixtures/snapshot-20261225.json --json" >"$OUT/quote-$e-$run.json" 2>&1
    done
    py_c merge "python nav_credit_spread.py quote examples/$e.json --snapshot fixtures/snapshot-20261225.json --json" >"$OUT/quote-$e-merge.json" 2>&1
    echo "QUOTE_RUN $e text_sha256=$(sha256sum <"$OUT/quote-$e-a.txt" | cut -c1-64) json_sha256=$(sha256sum <"$OUT/quote-$e-a.json" | cut -c1-64) json_merge_sha256=$(sha256sum <"$OUT/quote-$e-merge.json" | cut -c1-64)"
    check "$(cmp -s "$OUT/quote-$e-a.txt" "$OUT/quote-$e-b.txt" && cmp -s "$OUT/quote-$e-a.json" "$OUT/quote-$e-b.json" && cmp -s "$OUT/quote-$e-a.json" "$OUT/quote-$e-merge.json"; echo $?)" "quote $e from the fixture: same bytes twice (text, JSON) and at merge"
  done
  git -C "$(tree head)" show "$HEAD_:$T/README.md" | awk '/^```text$/ {f=1; next} f && /^```$/ {exit} f' >"$OUT/readme-block.txt"
  { cat "$OUT/quote-a666-epoch-8-a.txt"; echo; cat "$OUT/quote-binance-basis-a.txt"; } >"$OUT/quote-readme-pair.txt"
  diff "$OUT/readme-block.txt" "$OUT/quote-readme-pair.txt" | sed 's/^/README_BLOCK_DIFF /'
  check "$(cmp -s "$OUT/readme-block.txt" "$OUT/quote-readme-pair.txt"; echo $?)" "README's example output block ($(wc -l <"$OUT/readme-block.txt") lines) is byte-identical to the fixture quotes of a666-epoch-8 + binance-basis"
fi

if want 3; then
  step "3 independent reader of replay/inputs.csv.gz and headline quote recompute"
  py_c head "python -I /r/read_replay.py /src/$T /src/$T/replay/results.json" >"$OUT/reader.txt" 2>&1; rc=$?
  grep -v '^SKIP ' "$OUT/reader.txt"
  awk '/^SKIP / {sub(/ at .*/, ""); $3=""; print}' "$OUT/reader.txt" | sort | uniq -c | sed 's/^ */SKIP_REASON count=/'
  awk '/^SKIP FTT/ {print $3}' "$OUT/reader.txt" | python3 -I -c '
import sys, datetime as d
ts = [int(d.datetime.strptime(x.strip(), "%Y-%m-%dT%H:%MZ").replace(tzinfo=d.timezone.utc).timestamp()) for x in sys.stdin]
runs = []
for t in ts:
    if runs and t - runs[-1][1] == 3600: runs[-1][1] = t
    else: runs.append([t, t])
f = lambda t: d.datetime.fromtimestamp(t, d.timezone.utc).strftime("%Y-%m-%dT%H:%MZ")
for a, b in runs: print(f"SKIP_RUN {f(a)} .. {f(b)} hours={(b - a) // 3600 + 1}")'
  check "$([ $rc = 0 ] && grep -q '^READER_SUMMARY fields_checked=68 mismatches=0$' "$OUT/reader.txt"; echo $?)" "independent reader reproduces all 68 summary fields of results.json (4 runs x gross/net x 8 fields + 4 twelve-hourly tables)"
  check "$(grep -q '^SKIP_TOTAL FTT hours_skipped=50 hours_kept=13390' "$OUT/reader.txt" && grep -q 'COVER FTT_usdt cells=14173 .* missing=6 ' "$OUT/reader.txt"; echo $?)" "coverage: 6 missing hourly closes per coin in the window -> 50 replay hours skipped (24 h window needs 95%), 13390 kept"
  python3 -I - "$OUT/reader.txt" <<'PYEOF'
import re, sys
t = open(sys.argv[1]).read()
v = lambda pat: float(re.search(pat, t).group(1))
rows = [("net > 25% for 99% of September 2021", round(v(r"september_2021 share=([0-9.]+)") * 100), 99),
        ("net 191% at 00:00 7 Nov", round(v(r"net_7nov_00h=([0-9.]+)") * 100), 191),
        ("net 36% a day later", round(v(r"net_8nov_00h=([0-9.]+)") * 100), 36),
        ("FTT fell 9.8% between 15:00 and 16:00 on 6 Nov", round(-v(r"ftt_price 2022-11-06T15:00Z -> \S+ \(closes of hour keys 14:00, 15:00\): ([-+0-9.]+)") * 100, 1), 9.8),
        ("gross as high in May 2021 (highest earlier 306%)", round(v(r"ftt_gross_peak_may_2021=([0-9.]+)") * 100), 306)]
bad = 0
for name, got, want in rows:
    bad += got != want
    print(f"README_CLAIM {name}: reader {got} vs README {want} {'match' if got == want else 'MISMATCH'}")
print(f"README_CLAIMS checked={len(rows)} mismatches={bad}")
PYEOF
  check "$(python3 -I - "$OUT/reader.txt" <<'PYEOF' >/dev/null; echo $?
import re, sys
t = open(sys.argv[1]).read()
v = lambda pat: float(re.search(pat, t).group(1))
ok = (round(v(r"september_2021 share=([0-9.]+)") * 100) == 99 and round(v(r"net_7nov_00h=([0-9.]+)") * 100) == 191
      and round(v(r"net_8nov_00h=([0-9.]+)") * 100) == 36 and round(v(r"ftt_gross_peak_may_2021=([0-9.]+)") * 100) == 306
      and round(-v(r"ftt_price 2022-11-06T15:00Z -> \S+ \(closes of hour keys 14:00, 15:00\): ([-+0-9.]+)") * 100, 1) == 9.8)
sys.exit(0 if ok else 1)
PYEOF
)" "README November 2022 prose figures (99%, 191% -> 36%, -9.8%, 306%) match the reader"
  cp "$OUT/quote-a666-epoch-8-a.json" "$OUT/q-a666.json"; cp "$OUT/quote-binance-basis-a.json" "$OUT/q-basis.json"
  py_c head "python -I /r/quote_check.py /src/$T /out/q-a666.json /out/q-basis.json" >"$OUT/quote-check.txt" 2>&1; rc=$?
  cat "$OUT/quote-check.txt"
  check "$([ $rc = 0 ] && grep -q '^QUOTE_SUMMARY checks=16 mismatches=0$' "$OUT/quote-check.txt"; echo $?)" "headline quote figures recomputed independently (16 checks, incl. the penalty = SOL_USDC-26MAR27-30-P ask)"
fi

if want 4; then
  step "4 edge cases (head and merge)"
  for t in head merge; do py_c "$t" "python -I /r/edge.py /src/$T" >"$OUT/edge-$t.txt" 2>&1; done
  cat "$OUT/edge-head.txt"
  check "$(grep -q '^EDGE_SUMMARY cases=28 red=7 unexpected=0$' "$OUT/edge-head.txt" && cmp -s "$OUT/edge-head.txt" "$OUT/edge-merge.txt"; echo $?)" "28 edge cases behave as recorded (21 green, 7 red findings), identical at merge"
fi

if want 5; then
  step "5 named gate/formula mutants (one at a time on the head tree): PR tests, then reader/quote/edge detection"
  M=$(tree mut)
  python3 -I "$HERE/mutants.py" list
  python3 -I "$HERE/mutants.py" check "$M/$T"; check $? "every mutant's old text occurs exactly once at head"
  [ -s "$OUT/results-head-a.json" ] || py_c head "python nav_credit_spread.py replay --out /out/results-head-a.json" >/dev/null 2>&1
  for e in a666-epoch-8 binance-basis b24; do
    [ -s "$OUT/quote-$e-a.json" ] || py_c head "python nav_credit_spread.py quote examples/$e.json --snapshot fixtures/snapshot-20261225.json --json" >"$OUT/quote-$e-a.json" 2>&1
  done
  [ -s "$OUT/edge-head.txt" ] || py_c head "python -I /r/edge.py /src/$T" >"$OUT/edge-head.txt" 2>&1
  ids=$(python3 -I "$HERE/mutants.py" list | awk '/^MUTANT_SPEC/ {print $2}')
  [ "$MUTANTS" = all ] || ids=$MUTANTS
  killed=0 survived=0 errors=0 survivors="" undetected=""
  for id in $ids; do
    git -C "$M" checkout -q -- "$T/nav_credit_spread.py"
    python3 -I "$HERE/mutants.py" apply "$M/$T" "$id" || { check 1 "mutant $id applies"; continue; }
    git -C "$M" diff -U0 -- "$T/nav_credit_spread.py" | grep -E '^[-+][^-+]' | sed "s/^/MUTANT_DIFF $id /" | cut -c1-220
    py_c mut "python -m unittest test_nav_credit_spread" >"$OUT/mut-$id-tests.log" 2>&1
    ran=$(grep -oE '^Ran [0-9]+' "$OUT/mut-$id-tests.log" | awk '{print $2}')
    killers=$(grep -E '^(FAIL|ERROR): ' "$OUT/mut-$id-tests.log" | awk '{print $2}' | sort -u | paste -sd,)
    nbad=$(grep -cE '^(FAIL|ERROR): ' "$OUT/mut-$id-tests.log")
    status=killed; [ "$nbad" -gt 0 ] || status=survived
    grep -qE '^OK|^FAILED' "$OUT/mut-$id-tests.log" || status=error
    py_c mut "python nav_credit_spread.py replay --out /out/mut-$id-results.json" >"$OUT/mut-$id-replay.txt" 2>&1
    rdet=none
    if [ -s "$OUT/mut-$id-results.json" ]; then
      cmp -s "$OUT/mut-$id-results.json" "$OUT/results-head-a.json" && rres=same || rres=changed
      py_c head "python -I /r/read_replay.py /src/$T /out/mut-$id-results.json" >"$OUT/mut-$id-reader.txt" 2>&1
      rdet="reader_mismatches=$(grep -oE 'mismatches=[0-9]+' "$OUT/mut-$id-reader.txt" | cut -d= -f2)"
    else
      rres="no-output($(tail -1 "$OUT/mut-$id-replay.txt" | cut -c1-60 | tr ' ' _))"
    fi
    qch=0
    for e in a666-epoch-8 binance-basis b24; do
      py_c mut "python nav_credit_spread.py quote examples/$e.json --snapshot fixtures/snapshot-20261225.json --json" >"$OUT/mut-$id-quote-$e.json" 2>&1
      cmp -s "$OUT/mut-$id-quote-$e.json" "$OUT/quote-$e-a.json" || qch=$((qch + 1))
    done
    py_c mut "python -I /r/edge.py /src/$T" >"$OUT/mut-$id-edge.txt" 2>&1
    ech=$(diff <(grep '^EDGE ' "$OUT/edge-head.txt") <(grep '^EDGE ' "$OUT/mut-$id-edge.txt") | grep -c '^[<>]')
    [ "$(grep -c '^EDGE ' "$OUT/mut-$id-edge.txt")" -gt 0 ] || ech="harness-broke"
    eids=$(diff <(grep '^EDGE ' "$OUT/edge-head.txt") <(grep '^EDGE ' "$OUT/mut-$id-edge.txt") | awk '/^[<>]/ {print $3}' | sort -u | paste -sd,)
    det=no
    { [ "$rres" = changed ] || [ "$qch" -gt 0 ] || { [ "$ech" != harness-broke ] && [ "$ech" -gt 0 ]; }; } && det=yes
    echo "MUTANT_RESULT $id $status tests_ran=${ran:-0} tests_failed=$nbad killers=${killers:--} replay=$rres $rdet quotes_changed=$qch/3 edge_rows_changed=$ech ${eids:+($eids)} review_harness_detects=$det"
    case $status in killed) killed=$((killed + 1)) ;; survived) survived=$((survived + 1)); survivors="$survivors $id"; [ $det = yes ] || undetected="$undetected $id" ;; *) errors=$((errors + 1)) ;; esac
  done
  git -C "$M" checkout -q -- "$T/nav_credit_spread.py"
  check "$([ -z "$(git -C "$M" status --porcelain)" ]; echo $?)" "mutant tree restored"
  echo "MUTANTS total=$((killed + survived + errors)) killed=$killed survived=$survived errors=$errors survivors=${survivors# } undetected_by_review=${undetected# }"
  if [ "$MUTANTS" = all ]; then
    check "$([ "${survivors# }" = "$SURVIVE" ] && [ $errors = 0 ]; echo $?)" "survivors of the PR's tests are exactly the expected set ($SURVIVE), 0 harness errors"
    check "$([ -z "$undetected" ]; echo $?)" "every survivor is detected by this review's replay/quote/edge harness"
  fi
fi

if want 6; then
  step "6 claims at head as file:line"
  ok=0
  cite "$HEAD_" "$T/nav_credit_spread.py" 59 "return -math.log(max(1 - chance, 1e-9)) / years" || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 81 "2 * move * move if move is not None and move < 0 else 0.0" || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 93 "return math.sqrt(total / len(self.windows)) or None" || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 157 "if low <= days <= high and strike <= forward:" || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 176 'days = min((p["days"] for p in mine), key=lambda d: abs(d - method["tenor_days"]))' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 179 'if (p["days"] == days' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 181 'p["open_interest_usd"] >= gates["min_open_interest_usd"]' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 182 'p["ask"] <= gates["max_ask_over_bid"] * p["bid"]' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 219 'raise ValueError(f"not enough hourly prices for' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 223 "> 2 * HOUR:" || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 272 'seen = [r["high"] for c in self.puts for r in [self.quoted(c)] if r]' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 280 'math.isfinite(h["value"]) for h in coin["holdings"]' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 283 'total = sum(h["value"] for h in coin["holdings"])' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 288 'if h["kind"] not in method["loss_if_venue_fails"]:' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 420 "any(t - HOUR not in index[c] for c in coins)" || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 422 "lift = max(1.0, *(index[c][t - HOUR] / base[c] for c in coins)) * premium" || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 434 'if out and t - out[-1]["last"] <= gap * HOUR:' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 447 'record = next((t for t in sorted(series) if t >= event and series[t][column] > high), None)' || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 532 'sys.exit(f"nav_credit_spread: {type(error).__name__}: {error}")' || ok=1
  cite "$HEAD_" "$T/README.md" 63 "the worst figure priced in the same run" || ok=1
  cite "$HEAD_" "$T/README.md" 80 "- Gates: open interest of \$100,000 or more, ask no more than twice the bid, expiry 60 to 130 days out." || ok=1
  cite "$HEAD_" "$T/methodology.json" 14 '"min_strike_share_of_price": 0.3,' || ok=1
  cite "$HEAD_" "$T/methodology.json" 15 '"max_strike_share_of_price": 0.62' || ok=1
  cite "$HEAD_" "$T/test_nav_credit_spread.py" 183 "def test_nothing_after_an_hour_changes_that_hour(self):" || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 230 "self.premium[coin] = vol / (self.forecast[coin] * self.multiplier)" || ok=1
  cite "$HEAD_" "$T/nav_credit_spread.py" 252 "vol = self.forecast[claim] * self.multiplier" || ok=1
  cite "$HEAD_" "$T/README.md" 76 "- Model volatility = forecast x index lift x premium" || ok=1
  check $ok "every cited head line holds the quoted text"
  echo "README_GATES_LINE omits the 30%-62% strike-share gate of methodology.json L14-15 (finding, docs)"
fi

AFTER=$(live_nodes)
echo "LIVE_AFTER $AFTER" | tr '\n' ' '; echo
check "$([ "$BEFORE" = "$AFTER" ]; echo $?)" "live postfiatd containers unchanged (same state, start time, restart count)"
echo "# end $(date -u +%FT%TZ)"
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
