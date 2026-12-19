#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #817 (DRavlic, "Check each FastPay transfer certificate
# once in a proxy worker"): FASTPAY_VERIFY_ONCE_ENABLED (off by default) moves the strict-transfer owner + vote
# check into a worker thread and reuses a completed check for byte-identical cert_json + roster (256 entries,
# 30 s, 5 s worker timeout with main-thread fallback). Files: wallet-proxy/fastpay-verify-once.js,
# fastpay-verification-worker.js, fastpay-verification.js, rpc-routing.js, server.js, test_fastpay_durable.js,
# test_fastpay_verify_once.js.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir>
#   <postfiatl1v2 clone>  any clone of postfiatorg/postfiatl1v2 (missing pinned commits are fetched)
#   <scratch dir>         new or empty dir; a private clone + worktrees are made there (the clone given as
#                         $1 is never modified)
# Node runs only in throwaway node:20.20.2-bookworm containers (--rm, --network none, memory-capped). Only the
# one `npm ci` of step 2 uses the network. Live postfiatd containers are not touched. Trees: base = merge base;
# head = PR head; red = base + the PR's new test file only; fix = head + review-fix-worker-queue.patch (review-only
# suggestion for finding F1, never pushed). Every inserted file is removed in the last step.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N counts failed CHECK lines, not failing tests;
# expected failures are asserted by exact match: EXPECT_FAIL_<tree>, EDGE_<TREE>_FAIL).
set -uo pipefail
export TZ=UTC

BASE=e8d0b1ba8c933ae09959cc9acbab994a31cee301   # merge base of the PR (card pin)
HEAD_=164e03bf6b2cd43957d85bc1fb7d6e3439841e23  # PR #817 head (card pin)
IMG=node:20.20.2-bookworm
MEM=${MEM:-1536m}; CPUS=${CPUS:-2}
HERE=$(cd "$(dirname "$0")" && pwd)
W=wallet-proxy
NEWTEST=test_fastpay_verify_once.js
EDGE=review_pr817_edge.js
COUNT=review_pr817_count.js
BURST=review_pr817_burst.js
FIX=review-fix-worker-queue.patch
# reproducible per-file failures expected per tree (none: see README "Suites")
EXPECT_FAIL_base=${EXPECT_FAIL_base-}
EXPECT_FAIL_head=${EXPECT_FAIL_head-}
EDGE_IDS="e01 e02 e03 e04 e05 e06 e07 e08 e09 e10 e11 e12 e13 e14 e15 e16 e17"
EDGE_HEAD_FAIL=${EDGE_HEAD_FAIL-e14 e15 e17}  # F1 burst fallback (e14) + cold batching (e17); F2 BigInt (e15)
EDGE_FIX_FAIL=${EDGE_FIX_FAIL-e14 e15}        # the 1-file worker queue fixes e17 only; e14 needs the timer change too
# wall-clock assertions that fail on a loaded host (seen in the PR #795/#796 reviews on this host): per-file retries
TIMING_FLAKES=${TIMING_FLAKES-test_fastpay_certificate_finality.js test_fastpay_committee_quorum.js test_fastpay_hot_path.js test_fastpay_instant_push.js test_navswap_adapter.js test_read_replica_routing.js test_rpc_connection_lifecycle.js test_wallet_upstream_concurrency.js}
FLAKE_RETRIES=${FLAKE_RETRIES:-3}
CLASSIFY_RUNS=${CLASSIFY_RUNS:-5}

[ $# -eq 2 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir>" >&2; exit 2; }
for tool in git docker python3 sha256sum grep awk sed sort wc; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" && SCR=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "scratch dir not empty" >&2; exit 2; }
SRC=$SCR/src; OUT=$SCR/out; T=$SCR/trees
mkdir -p "$OUT" "$T"

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*  ($(date -u +%FT%TZ))"; }
node_c() { # <tree dir> <args...> : run in the pinned image, offline, tree at /src (cwd = repo root, like run_tests.js)
  local dir=$1; shift
  docker run --rm --network none --cpus "$CPUS" --memory "$MEM" --memory-swap "$MEM" --pids-limit 512 \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e CI=true -v "$dir:/src" -w /src "$IMG" "$@"
}
node_e() { # <tree dir> <env NAME=VALUE or -> <args...> : node_c with one extra environment variable
  local dir=$1 kv=$2; shift 2
  if [ "$kv" = - ]; then node_c "$dir" "$@"; return; fi
  docker run --rm --network none --cpus "$CPUS" --memory "$MEM" --memory-swap "$MEM" --pids-limit 512 \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e CI=true -e "$kv" -v "$dir:/src" -w /src "$IMG" "$@"
}
firstfail() { # <file> : first assertion/error line of a failed test output
  grep -E -m 2 'AssertionError|Error:|actual:|expected:|message:' "$1" | sed 's/^ */  | /' | cut -c1-220
}
suite() { # <tree> : every wallet-proxy/test_*.js on its own (as run_tests.js does), failures retried
  local tree=$1 dir=$T/$1 f rc rc2 r tries n=0 bad="" ; local log=$OUT/suite-$tree
  mkdir -p "$log"; : >"$OUT/firstfail-$tree"
  for f in $(cd "$dir/$W" && find . -maxdepth 1 -name 'test_*.js' -printf '%f\n' | LC_ALL=C sort); do
    n=$((n + 1))
    node_c "$dir" timeout 120 node "$W/$f" >"$log/$f.out" 2>&1; rc=$?
    if [ $rc -ne 0 ]; then
      echo "$f" >>"$OUT/firstfail-$tree"
      tries=1; [[ " $TIMING_FLAKES " == *" $f "* ]] && tries=$FLAKE_RETRIES
      for r in $(seq 1 "$tries"); do
        node_c "$dir" timeout 120 node "$W/$f" >"$log/$f.retry$r.out" 2>&1; rc2=$?
        [ $rc2 -eq 0 ] && break
      done
      echo "SUITE $tree rc=$rc retry_rc=$rc2 retries=$r $f"
      firstfail "$log/$f.out"
      if [ $rc2 -ne 0 ]; then bad="$bad $f"; else echo "SUITE $tree FLAKE $f (failed, passed on retry $r)"; fi
    else
      echo "SUITE $tree rc=0 $f"
    fi
  done
  bad=$(echo "$bad" | xargs -n1 2>/dev/null | sort | xargs)
  local nbad; nbad=$(echo "$bad" | wc -w)
  echo "SUITE_TOTAL $tree files=$n pass=$((n - nbad)) fail=$nbad failing=[${bad}]"
  local want_var=EXPECT_FAIL_$tree; local want; want=$(echo "${!want_var}" | xargs -n1 2>/dev/null | sort | xargs)
  [ "$bad" = "$want" ]; check $? "$tree: reproducible per-file failures = [${want}] (got [${bad}])"
}

step "1. pins, diff, versions"
for c in "$BASE" "$HEAD_"; do
  git -C "$REPO" cat-file -e "$c^{commit}" 2>/dev/null ||
    git -C "$REPO" fetch -q https://github.com/postfiatorg/postfiatl1v2.git "pull/817/head" main 2>/dev/null
done
git clone -q --no-local "$REPO" "$SRC" 2>/dev/null || git clone -q "$REPO" "$SRC"
for c in "$BASE" "$HEAD_"; do git -C "$SRC" cat-file -e "$c^{commit}" 2>/dev/null || git -C "$SRC" fetch -q "$REPO" "$c"; done
echo "base   $BASE"; echo "head   $HEAD_"
mb=$(git -C "$SRC" merge-base "$BASE" "$HEAD_")
[ "$mb" = "$BASE" ]; check $? "base $BASE is an ancestor of head (merge-base = $mb)"
nowhead=$(git ls-remote https://github.com/postfiatorg/postfiatl1v2.git refs/pull/817/head | awk '{print $1}')
echo "PR head now: ${nowhead:-unknown}; moved since the card: $([ "$nowhead" = "$HEAD_" ] && echo no || echo yes)"
echo "PR commits (UTC):"
git -C "$SRC" log --reverse --date=iso-strict-local --format='  %H %ad %an %s' "$BASE..$HEAD_"
git -C "$SRC" diff --stat "$BASE" "$HEAD_" | sed 's/^/  /'
nf=$(git -C "$SRC" diff --name-only "$BASE" "$HEAD_" | wc -l)
[ "$nf" -eq 7 ]; check $? "PR diff touches 7 files (got $nf)"
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "image $IMG missing (pull it first)"; exit 2; }
echo "image $IMG digest $(docker image inspect "$IMG" --format '{{index .RepoDigests 0}}')"
echo "node $(docker run --rm --network none "$IMG" node -v) npm $(docker run --rm --network none "$IMG" npm -v)"
echo "limits: --memory $MEM --memory-swap $MEM --cpus $CPUS --pids-limit 512 --network none (tests); host nproc $(nproc)"

step "2. trees and dependencies"
for t in base red; do git -C "$SRC" worktree add -q --detach "$T/$t" "$BASE"; done
for t in head fix; do git -C "$SRC" worktree add -q --detach "$T/$t" "$HEAD_"; done
git -C "$T/red" show "$HEAD_:$W/$NEWTEST" >"$T/red/$W/$NEWTEST"
echo "red tree = base + $W/$NEWTEST from head; status:"; git -C "$T/red" status --porcelain | sed 's/^/  /'
git -C "$T/fix" apply "$HERE/$FIX"; check $? "fix tree = head + $FIX (review-only, applies cleanly)"
git -C "$T/fix" diff --stat | sed 's/^/  fix | /'
locks=$(for t in base head; do git -C "$T/$t" rev-parse "HEAD:$W/package-lock.json"; done | sort -u | wc -l)
[ "$locks" -eq 1 ]; check $? "wallet-proxy/package-lock.json identical in base and head ($(git -C "$T/head" rev-parse "HEAD:$W/package-lock.json"))"
mkdir -p "$OUT/deps"; cp "$T/head/$W/package.json" "$T/head/$W/package-lock.json" "$OUT/deps/"
docker run --rm --network bridge --memory "$MEM" --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$OUT/deps:/d" -w /d "$IMG" \
  npm ci --ignore-scripts --no-audit --no-fund >"$OUT/npm-ci.out" 2>&1; rc=$?
grep -v 'npm notice' "$OUT/npm-ci.out" | tail -2 | sed 's/^/  npm | /'
check $rc "npm ci --ignore-scripts (the only networked step)"
for t in base red head fix; do
  cp -a "$OUT/deps/node_modules" "$T/$t/$W/"
  git -C "$T/$t" check-ignore -q "$W/node_modules"; check $? "$t: $W/node_modules is git-ignored"
done

step "3. red/green (card step 1): the PR's $NEWTEST and test_fastpay_durable.js"
for t in head red; do
  node_c "$T/$t" timeout 180 node "$W/$NEWTEST" >"$OUT/rg-$t.out" 2>&1; rc=$?
  echo "REDGREEN $t $NEWTEST rc=$rc"
  grep -E "^PASS |Cannot find module|AssertionError" "$OUT/rg-$t.out" | head -3 | sed "s/^/  $t | /"
  if [ "$t" = red ]; then
    [ $rc -ne 0 ] && grep -q "Cannot find module './fastpay-verify-once'" "$OUT/rg-$t.out"
    check $? "red (base + PR test only) fails because ./fastpay-verify-once does not exist at base (rc=$rc)"
  else
    [ $rc -eq 0 ] && grep -q '^PASS FastPay verify once' "$OUT/rg-$t.out"; check $? "head $NEWTEST passes (rc=$rc)"
  fi
done
node_c "$T/head" timeout 180 node "$W/test_fastpay_durable.js" >"$OUT/rg-durable.out" 2>&1; rc=$?
echo "REDGREEN head test_fastpay_durable.js rc=$rc"; grep -E '^PASS ' "$OUT/rg-durable.out" | sed 's/^/  head | /'
[ $rc -eq 0 ]; check $? "head test_fastpay_durable.js passes (flag unset = off path assertions)"

step "4. full wallet-proxy suite, every test_*.js alone, at base and head"
for t in base head; do suite "$t"; done

step "5. classification: every file with a first-try failure, $CLASSIFY_RUNS runs alone on base and head"
for t in base head; do echo "first-try failures $t: [$(xargs <"$OUT/firstfail-$t")]"; done
single=$(cat "$OUT/firstfail-base" "$OUT/firstfail-head" | awk NF | sort -u | xargs)
echo "files to classify: [$single]"
for f in $single; do
  declare -A cls=()
  for t in base head; do
    [ -f "$T/$t/$W/$f" ] || { echo "CLASSIFY $f $t absent"; cls[$t]=na; continue; }
    k=0
    for i in $(seq 1 "$CLASSIFY_RUNS"); do
      node_c "$T/$t" timeout 120 node "$W/$f" >"$OUT/classify-$t-$f-$i.out" 2>&1 || { k=$((k + 1)); firstfail "$OUT/classify-$t-$f-$i.out" | head -1; }
    done
    echo "CLASSIFY $f $t failed $k/$CLASSIFY_RUNS"
    cls[$t]=$k
  done
  touched=$(git -C "$SRC" diff --name-only "$BASE" "$HEAD_" -- "$W/$f" | wc -l)
  if [ "${cls[head]}" != na ] && [ "${cls[head]}" -gt 0 ] && { [ "${cls[base]}" = na ] || [ "${cls[base]}" -eq 0 ]; } && [ "$touched" -eq 1 ]; then
    v="PR-caused (file changed by the PR, fails only at head)"
  elif [ "$touched" -eq 0 ]; then
    v="pre-existing/timing (file not changed by the PR)"
  else
    v="changed by the PR, no head-only failure in $CLASSIFY_RUNS runs -> timing"
  fi
  echo "CLASSIFY_RESULT $f base=${cls[base]}/$CLASSIFY_RUNS head=${cls[head]}/$CLASSIFY_RUNS touched_by_pr=$touched -> $v"
  [[ "$v" != PR-caused* ]]; check $? "$f: not a PR-caused failure"
  unset cls
done

step "6. review-only edge cases (card step 2) at head and fix ($EDGE)"
for t in head fix; do
  cp "$HERE/tests/$EDGE" "$T/$t/$W/$EDGE"
  echo "inserted: $t $(git -C "$T/$t" status --porcelain | tr '\n' ' ')"
  node_c "$T/$t" timeout 600 node "$W/$EDGE" >"$OUT/edge-$t.out" 2>&1; rc=$?
  sed "s/^/EDGE $t /" "$OUT/edge-$t.out" | grep -E '^EDGE [a-z]+ (CASE|EDGE_SUMMARY)'
  echo "EDGE $t exit=$rc"
  got=$(sed -n -E 's/^CASE (e[0-9]+) (PASS|FAIL) .*/\1 \2/p' "$OUT/edge-$t.out")
  [ "$(echo "$got" | awk 'NF' | wc -l)" -eq "$(echo "$EDGE_IDS" | wc -w)" ]; check $? "$t: all $(echo "$EDGE_IDS" | wc -w) edge cases reported"
  failed=$(echo "$got" | awk '$2=="FAIL"{print $1}' | xargs)
  want_var=EDGE_$(echo "$t" | tr '[:lower:]' '[:upper:]')_FAIL
  [ "$failed" = "${!want_var}" ]; check $? "$t: failing edge cases = [${!want_var}] (got [$failed])"
done
node_c "$T/fix" timeout 180 node "$W/$NEWTEST" >"$OUT/fix-newtest.out" 2>&1; rc=$?
echo "FIX $NEWTEST rc=$rc"; [ $rc -eq 0 ]; check $? "fix tree still passes the PR's $NEWTEST"

step "7. certificate checks per stored + applied pair (card step 3, $COUNT), flag values off/on/invalid"
# <tree> <FASTPAY_VERIFY_ONCE_ENABLED value or 'unset'> <expected checks per pair, or 'reject'>
while read -r t v want; do
  cp "$HERE/tests/$COUNT" "$T/$t/$W/$COUNT"
  val=${v//_/ }   # '_TRUE_' -> ' TRUE ' (whitespace is trimmed by parseBooleanValue)
  if [ "$v" = unset ]; then kv=-; else kv="FASTPAY_VERIFY_ONCE_ENABLED=$val"; fi
  node_e "$T/$t" "$kv" timeout 180 node "$W/$COUNT" >"$OUT/count-$t-$v.out" 2>&1; rc=$?
  line=$(grep -m1 '^COUNT ' "$OUT/count-$t-$v.out")
  err=$(grep -m1 -E 'must be true or false|Error' "$OUT/count-$t-$v.out" | cut -c1-160)
  echo "COUNT_RUN tree=$t flag=[$val] rc=$rc ${line:-:: $err}"
  if [ "$want" = reject ]; then
    [ $rc -ne 0 ] && [[ "$err" == *"FASTPAY_VERIFY_ONCE_ENABLED must be true or false"* ]]
    check $? "$t flag=[$val]: proxy refuses to start (rc=$rc)"
  else
    got=$(echo "$line" | sed -n -E 's/.* cert_checks_per_pair=([0-9]+) .*/\1/p')
    [ $rc -eq 0 ] && [ "$got" = "$want" ]; check $? "$t flag=[$val]: $want certificate check(s) per stored+applied pair (got ${got:-none})"
  fi
done <<'EOF'
base unset 2
head unset 2
head false 2
head 0 2
head true 1
head 1 1
head _TRUE_ 1
head garbage reject
head yes reject
EOF

step "8. finding F1 detail: reply timing for queued checks, cold worker (${BURST}, no timeout), head vs fix"
for t in head fix; do
  cp "$HERE/tests/$BURST" "$T/$t/$W/$BURST"
  node_e "$T/$t" COLD=1 timeout 300 node "$W/$BURST" 1,40,120 >"$OUT/burst-$t.out" 2>&1; rc=$?
  sed "s/^/BURST_RUN $t /" "$OUT/burst-$t.out" | grep 'BURST N='
  [ $rc -eq 0 ] && [ "$(grep -c '^BURST N=' "$OUT/burst-$t.out")" -eq 3 ]; check $? "$t burst probe completed (rc=$rc)"
done

step "9. revert: remove every inserted review file, worktrees back to their commits"
for t in head fix; do rm -f "$T/$t/$W/$EDGE" "$T/$t/$W/$BURST"; done
rm -f "$T/base/$W/$COUNT" "$T/head/$W/$COUNT" "$T/red/$W/$NEWTEST"
git -C "$T/fix" checkout -q -- "$W/fastpay-verification-worker.js"
for t in base red head fix; do
  s=$(git -C "$T/$t" status --porcelain); d=$(git -C "$T/$t" diff HEAD | wc -l)
  echo "after:  $t status_lines=$(echo -n "$s" | grep -c .) diff_lines=$d HEAD=$(git -C "$T/$t" rev-parse HEAD)"
  [ -z "$s" ] && [ "$d" -eq 0 ]; check $? "$t clean after revert"
done

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
