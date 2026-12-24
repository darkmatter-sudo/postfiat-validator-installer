#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #863 (kwandoletcher, "pftl_uniswap_proofs: test 25
# refusal clauses of the export proof"): 25 new tests in mod refusals of crates/pftl_uniswap_proofs/src/tests.rs,
# one per refusal clause of crates/pftl_uniswap_proofs/src/lib.rs (unchanged by the PR). The PR also claims nine
# other clauses are always refused by an earlier check. Sibling PR #864 adds mod bindings to the same file.
# Scope: crate postfiat-pftl-uniswap-proofs only. No live network, no devnet, nothing pushed upstream; live
# postfiatd containers are only read (docker inspect), never exec'd. No keys or wallets are used.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir>
#   <postfiatl1v2 clone>  any clone of postfiatorg/postfiatl1v2 (missing pinned commits are fetched)
#   <scratch dir>         new or empty dir; one private clone per tree is made there ($1 is never modified)
# Env: STEPS="1 2 3 4 5" (default), MUTANTS="all" (dev only: e.g. "K01 X03").
# Cargo runs only in throwaway rust:1.95.0-bookworm containers (--rm, memory-capped, nice 15). Only the
# toolchain/dependency fetch of step 1 uses the network; every build, lint and test runs --network none --offline.
# Trees (each its own clone, each with its own CARGO_TARGET_DIR):
#   base = 85c307b1 (PR base = merge base with main)   head = 5d4ec17b (PR head)
#   m863 = main 81ce9a9f + PR #863                     m863_864 = main + #863 + #864 (sibling, count only)
#   mut  = head + review_tests.rs appended to tests.rs (mod review_pr863), then one mutants.py mutant at a
#          time (lib.rs restored from git before each mutant)
#   mutm = main + #863 + review_tests.rs + review_tests_main.rs (mod review_pr863_main, NATIVE_ONLY witnesses that
#          need main), then the nine E mutants again: main's R16 (804fdb67) changed the cited earlier checks
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0. Recorded observations
# print as OBS lines; one line per mutant as MUTANT_RESULT.
set -uo pipefail
export TZ=UTC LC_ALL=C

BASE=85c307b1784b60bd532f203ed9c4a4119484ce99   # PR #863 base = merge base with main
HEAD_=5d4ec17ba6a901c7df8de26df79804f6a0485f35  # PR #863 head
MAIN=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # postfiatl1v2 main (card pin)
P864=6526b8be13634440d2029f9d5172f512bc6b5478   # sibling PR #864 head
UP=https://github.com/postfiatorg/postfiatl1v2.git
IMG=rust:1.95.0-bookworm
MEM=${MEM:-4500m}; CPUS=${CPUS:-3}; BUILD_JOBS=${BUILD_JOBS:-2}
CACHE=${PR863_CACHE:-$HOME/.cache/pr863}
RUSTUP_DIR=$CACHE/rustup; CARGO_DIR=$CACHE/cargo
HERE=$(cd "$(dirname "$0")" && pwd)
CR=crates/pftl_uniswap_proofs
LIB=$CR/src/lib.rs
TS=$CR/src/tests.rs
PKG=postfiat-pftl-uniswap-proofs
STEPS=${STEPS:-1 2 3 4 5}
MUTANTS=${MUTANTS:-all}
MUT_TIMEOUT=${MUT_TIMEOUT:-1800}

[ $# -eq 2 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir>" >&2; exit 2; }
for tool in git docker python3 sha256sum grep awk sed sort comm wc cmp timeout; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" && SCR=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "scratch dir not empty" >&2; exit 2; }
mkdir -p "$RUSTUP_DIR" "$CARGO_DIR" "$SCR/out"
OUT=$SCR/out

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
want() { grep -qw "$1" <<<" $STEPS "; }
step() { echo; echo "## $*  ($(date -u +%FT%TZ))"; }
tree() { echo "$SCR/$1"; }
tgt() { echo "$SCR/target-$1"; }   # one target dir per tree: never share artifacts between checkouts
docker_c() { # <net> <tree> -- <cmd...>
  local net=$1 t=$2; shift 3
  mkdir -p "$(tgt "$t")/tmp"
  docker run --rm --network "$net" --cpus "$CPUS" --memory "$MEM" --memory-swap "$MEM" \
    --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e CARGO_TARGET_DIR=/target -e TMPDIR=/target/tmp \
    -e CARGO_BUILD_JOBS="$BUILD_JOBS" -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never \
    -e CARGO_PROFILE_DEV_DEBUG=0 -e CARGO_PROFILE_TEST_DEBUG=0 -e PATH=/usr/local/cargo/bin:/usr/bin:/bin \
    -v "$RUSTUP_DIR:/rustup" -v "$CARGO_DIR:/cargo" -v "$(tgt "$t"):/target" -v "$(tree "$t"):/src" \
    -w /src "$IMG" nice -n 15 "$@"
}
crate_test() { # <tree> <log> [extra test args] : cargo test --locked -p PKG (offline); prints rc
  local t=$1 log=$2; shift 2
  find "$(tree "$t")/$CR/src" -name '*.rs' -exec touch {} +
  docker_c none "$t" -- timeout -k 30 "$MUT_TIMEOUT" cargo test --locked --offline -p "$PKG" -- "$@" >"$log" 2>&1
  echo $?
}
lib_results() { # <log> : "<status> <name>" per test line
  sed -n -E 's/^test (.+) \.\.\. (ok|FAILED|ignored)(, .*)?$/\2 \1/p' "$1" | sort -k2
}
totals() { # <log> : passed failed ignored result_lines
  awk '/^test result:/ { for (i = 1; i <= NF; i++) { if ($(i) ~ /^passed;?$/) p += $(i-1);
         if ($(i) ~ /^failed;?$/) f += $(i-1); if ($(i) ~ /^ignored;?$/) g += $(i-1) } b++ }
       END { printf "%d %d %d %d\n", p, f, g, b }' "$1"
}
panic_of() { # <log> <test> : panic location + message printed for a failed test
  awk -v t="$2" '$0 == "---- " t " stdout ----" {on = 1; next} on && (/^---- / || /^failures:$/) {exit} on && NF' "$1" | head -6 | cut -c1-220
}
live_nodes() { # read-only: name, state, start time of local postfiatd containers (no exec)
  docker ps -a --filter name=postfiatd --format '{{.Names}}' | sort | while read -r c; do
    docker inspect -f '{{.Name}} {{.State.Status}} {{.State.StartedAt}} restarts={{.RestartCount}}' "$c"
  done
}
has_pins() { local c; for c in "$BASE" "$HEAD_" "$MAIN" "$P864"; do git -C "$1" cat-file -e "$c^{commit}" 2>/dev/null || return 1; done; }
clone_tree() { # <name> <commit>
  git clone -q --no-checkout "$REPO" "$(tree "$1")" &&
    { has_pins "$(tree "$1")" || git -C "$(tree "$1")" fetch -q "$UP" "$MAIN" pull/863/head pull/864/head; } &&
    git -C "$(tree "$1")" checkout -q --detach "$2"
}
fresh_at() { # <tree> <commit>
  local G; G=$(tree "$1"); git clone -q --no-checkout "$(tree head)" "$G" && git -C "$G" checkout -q --detach "$2"
}
merge_in() { # <tree> <commit> <label> : merge, print conflict files (if any), grade clean
  local G; G=$(tree "$1")
  echo "\$ git merge --no-ff --no-edit $2   ($3)"
  git -C "$G" -c user.name=review -c user.email=review@invalid merge --no-ff --no-edit "$2" >"$OUT/merge-$1-$3.log" 2>&1
  local rc=$?
  sed "s/^/MERGE $3 /" "$OUT/merge-$1-$3.log"
  git -C "$G" diff --name-only --diff-filter=U | sed "s/^/CONFLICT_FILE $3 /"
  echo "MERGE_SUMMARY $3 rc=$rc conflict_files=$(git -C "$G" diff --name-only --diff-filter=U | wc -l)"
  [ "$rc" = 0 ] && [ -z "$(git -C "$G" diff --name-only --diff-filter=U)" ]
}
cite() { # <tree> <commit> <file> <line> <expected substring> : print the pinned line, grade it
  local got; got=$(git -C "$(tree "$1")" show "$2:$3" | sed -n "$4p")
  echo "CITE ${2:0:8}:$3:$4: $got"
  grep -qF -- "$5" <<<"$got"
}

BEFORE=$(live_nodes)
NR=$OUT/refusals   # names of the PR's refusals tests (written in step 1)

if want 1; then
step "1. pins, scope, merges (main; main + #864), toolchain and dependency fetch"
echo "# live node containers (before):"; echo "${BEFORE:-<none>}"
echo "steps: $STEPS mutants: $MUTANTS MEM=$MEM CPUS=$CPUS BUILD_JOBS=$BUILD_JOBS"
for f in review-run.sh mutants.py review_tests.rs review_tests_main.rs; do echo "sha256 review $f $(sha256sum <"$HERE/$f" | cut -d' ' -f1)"; done
git ls-remote "$UP" refs/pull/863/head refs/pull/864/head refs/heads/main | sed 's/^/ls-remote /'
clone_tree head "$HEAD_"; check $? "head tree at $HEAD_"
has_pins "$(tree head)"; check $? "head tree holds base, head, main and #864 head commits"
H=$(tree head)
MB=$(git -C "$H" merge-base "$HEAD_" "$MAIN"); echo "merge-base(head, main) = $MB"
[ "$MB" = "$BASE" ]; check $? "merge base of head and main is the pinned base"
git -C "$H" log --date=iso-strict-local --format='PR commit %H %cd %s' "$BASE..$HEAD_"
git -C "$H" diff --numstat "$BASE" "$HEAD_" | sed 's/^/PR numstat /'
[ "$(git -C "$H" diff --numstat "$BASE" "$HEAD_")" = "257	0	$TS" ]; check $? "PR changes exactly one file: $TS +257/-0"
[ "$(sed -n '582p;583p' "$H/$LIB" | tr '\n' ' ')" = "#[cfg(test)] mod tests; " ]
check $? "$TS is compiled only under #[cfg(test)] ($LIB L582-583): the PR is test-only"
git -C "$H" diff -U0 "$BASE" "$HEAD_" -- "$TS" | grep -E '^@@' | sed 's/^/PR hunk /'
for r in "$BASE" "$HEAD_" "$MAIN" "$P864"; do
  echo "sha256 $r $LIB $(git -C "$H" show "$r:$LIB" | sha256sum | cut -d' ' -f1)"
done
[ "$(git -C "$H" rev-parse "$BASE:$LIB")" = "$(git -C "$H" rev-parse "$MAIN:$LIB")" ] &&
  [ "$(git -C "$H" rev-parse "$BASE:$LIB")" = "$(git -C "$H" rev-parse "$HEAD_:$LIB")" ]
check $? "$LIB is the same blob at base, head and main (the clauses under test did not move)"
git -C "$H" diff --stat "$BASE" "$MAIN" -- "$CR" | sed 's/^/main-vs-base crate /'
git -C "$H" show "$HEAD_:$TS" | python3 -I -c '
import re, sys
src = sys.stdin.read().split("\n")
start = next(i for i, l in enumerate(src) if l.startswith("mod refusals {"))
end = next(i for i in range(start + 1, len(src)) if src[i] == "}")
for i in range(start, end):
    if src[i].strip() == "#[test]":
        m = re.match(r"\s*fn (\w+)\(", src[i + 1])
        print(f"{m.group(1)} {i + 2}")
' >"$NR"
sed 's/^/REFUSALS_TEST /' "$NR"
[ "$(wc -l <"$NR")" = 25 ]; check $? "mod refusals holds 25 tests"
python3 -I "$HERE/mutants.py" dry <(git -C "$H" show "$HEAD_:$LIB") | sed 's/^/DRY /'
check "${PIPESTATUS[0]}" "mutants.py dry: every mutant's old text occurs exactly once in head lib.rs and changes it"
python3 -I "$HERE/mutants.py" list | awk -F'\t' '$1 ~ /^K/ {print $3}' | sort >"$OUT/ktests"
awk '{print $1}' "$NR" | sort >"$OUT/rtests"
cmp -s "$OUT/ktests" "$OUT/rtests"; check $? "the 25 knock-outs K01-K25 map one-to-one onto the 25 refusals tests"
clone_tree base "$BASE"; check $? "base tree at $BASE"
fresh_at m863 "$MAIN"; check $? "m863 tree at main"
merge_in m863 "$HEAD_" pr863-onto-main; check $? "PR #863 merges onto main $MAIN with no conflict"
[ "$(git -C "$(tree m863)" diff --name-only "$MAIN" HEAD)" = "$TS" ]; check $? "m863 changes only $TS relative to main"
fresh_at m863_864 "$MAIN"; check $? "m863_864 tree at main"
merge_in m863_864 "$HEAD_" pr863-onto-main; check $? "#863 onto main (step 1 of 2)"
merge_in m863_864 "$P864" pr864-onto-main+863; check $? "#864 then merges onto main + #863 with no conflict"
for t in m863 m863_864; do
  echo "MERGED $t head=$(git -C "$(tree "$t")" rev-parse HEAD) tree=$(git -C "$(tree "$t")" rev-parse 'HEAD^{tree}')"
done
docker image inspect "$IMG" >/dev/null 2>&1; check $? "image $IMG present locally (never pulled by this script)"
echo "image id: $(docker image inspect -f '{{.Id}}' "$IMG" 2>/dev/null)"
cat "$H/rust-toolchain.toml"
for t in head m863; do
  docker_c bridge "$t" -- cargo fetch --locked >"$OUT/fetch-$t.log" 2>&1; check $? "toolchain + cargo fetch --locked ($t)"
done
docker_c none head -- cargo --version; docker_c none head -- rustc --version
docker_c none head -- cargo fmt --version; docker_c none head -- cargo clippy --version
fi

if want 2; then
step "2. cargo test --locked -p $PKG at base, head, main + #863, main + #863 + #864; fmt and clippy (head, main + #863)"
declare -A WANT=([base]=21 [head]=46 [m863]=46 [m863_864]=76)
for t in base head m863 m863_864; do
  echo "\$ cargo test --locked --offline -p $PKG   (tree $t, $(git -C "$(tree "$t")" rev-parse HEAD))"
  rc=$(crate_test "$t" "$OUT/test-$t.log")
  read -r p f g b < <(totals "$OUT/test-$t.log")
  grep -E '^test result:|Running |Doc-tests' "$OUT/test-$t.log" | sed "s/^/COUNT $t /"
  echo "TOTAL $t rc=$rc passed=$p failed=$f ignored=$g result_lines=$b"
  [ "$rc" = 0 ] && [ "$f" = 0 ] && [ "$p" = "${WANT[$t]}" ]; check $? "$t: rc 0, $p passed (want ${WANT[$t]}), 0 failed"
done
lib_results "$OUT/test-head.log" | grep ' tests::refusals::' | sed 's/^/HEAD_TEST /'
[ "$(lib_results "$OUT/test-head.log" | grep -c '^ok tests::refusals::')" = 25 ]; check $? "head: all 25 refusals tests ran and passed"
[ "$(lib_results "$OUT/test-m863_864.log" | grep -c '^ok tests::bindings::')" = 30 ]; check $? "m863_864: #864's 30 bindings tests pass next to #863's"
comm -13 <(lib_results "$OUT/test-base.log" | awk '{print $2}') <(lib_results "$OUT/test-head.log" | awk '{print $2}') >"$OUT/new-head"
[ "$(grep -c '^tests::refusals::' "$OUT/new-head")" = 25 ] && [ "$(wc -l <"$OUT/new-head")" = 25 ]
check $? "head adds exactly the 25 refusals tests to base"
for t in head m863; do
  echo "\$ cargo fmt -p $PKG -- --check   (tree $t)"
  docker_c none "$t" -- cargo fmt -p "$PKG" -- --check >"$OUT/fmt-$t.log" 2>&1; rc=$?
  sed "s/^/FMT $t /" "$OUT/fmt-$t.log" | head -40
  check "$rc" "$t: cargo fmt --check clean for $PKG"
  echo "\$ cargo clippy --locked --offline -p $PKG --all-targets -- -D warnings   (tree $t)"
  docker_c none "$t" -- cargo clippy --locked --offline -p "$PKG" --all-targets -- -D warnings >"$OUT/clippy-$t.log" 2>&1; rc=$?
  grep -E '^(warning|error)(\[|:)|Finished|Checking postfiat-pftl' "$OUT/clippy-$t.log" | sed "s/^/CLIPPY $t /" | head -40
  check "$rc" "$t: cargo clippy -D warnings clean for $PKG (--all-targets, so tests.rs is linted too)"
done
fi

if want 3; then
step "3. mutants on head + review_tests.rs: 25 knock-outs, 9 earlier-check clauses, 5 extra (mutants.py)"
M=$(tree mut); clone_tree mut "$HEAD_"; check $? "mut tree at $HEAD_"
cat "$HERE/review_tests.rs" >>"$M/$TS"
git -C "$M" diff --numstat | sed 's/^/MUT_TREE numstat /'
[ "$(git -C "$M" diff --name-only)" = "$TS" ]; check $? "mut tree: only $TS changed (review tests appended)"
python3 -I "$HERE/mutants.py" list >"$OUT/mutants.tsv"
if [ "$MUTANTS" != all ]; then
  awk -F'\t' -v s=" $MUTANTS " 'index(s, " " $1 " ")' "$OUT/mutants.tsv" >"$OUT/m.tmp" && mv "$OUT/m.tmp" "$OUT/mutants.tsv"
fi
echo "mutants: $(wc -l <"$OUT/mutants.tsv")"
echo "\$ baseline: unmutated mut tree (cargo test ... -- --show-output)"
rc=$(crate_test mut "$OUT/mut-baseline.log" --show-output); read -r p f g b < <(totals "$OUT/mut-baseline.log")
echo "BASELINE rc=$rc passed=$p failed=$f"
lib_results "$OUT/mut-baseline.log" | grep ' tests::review_pr863::' | sed 's/^/REVIEW_TEST /'
# the earlier check's refusal message for each e_* witness (printed by the test, captured by --show-output)
awk '/^---- tests::review_pr863::e[0-9]+_.* stdout ----$/ {t = $2} /^REVIEW_REFUSAL / && t {sub(/^tests::review_pr863::/, "", t); print "EARLIER " t ": " substr($0, 16); t = ""}' "$OUT/mut-baseline.log"
[ "$rc" = 0 ] && [ "$p" = 60 ]; check $? "mut tree baseline passes 60/60 (46 head + 14 review tests) before any mutant"
[ "$(lib_results "$OUT/mut-baseline.log" | grep -c '^ok tests::review_pr863::')" = 14 ]; check $? "all 14 review tests pass at head"
k=0; e=0; x=0; bad=0
while IFS=$'\t' read -r id expect test lines file; do
  echo; echo "### $id $lines expect=$expect test=$test"
  git -C "$M" checkout -q -- "$LIB"
  python3 -I "$HERE/mutants.py" show "$id" "$M/$LIB" | sed "s/^/DIFF $id /"
  python3 -I "$HERE/mutants.py" apply "$id" "$M/$LIB"; ap=$?
  [ "$ap" = 0 ] && [ "$(git -C "$M" diff --name-only -- "$LIB")" = "$file" ]; check $? "$id applied exactly once to $file"
  rc=$(crate_test mut "$OUT/mut-$id.log"); read -r p f g b < <(totals "$OUT/mut-$id.log")
  failed=$(lib_results "$OUT/mut-$id.log" | awk '$1 == "FAILED" {print $2}')
  ce=$(grep -c '^error\[' "$OUT/mut-$id.log")
  echo "MUTANT_RUN $id rc=$rc passed=$p failed=$f compile_error=$ce"
  for t in $failed; do echo "FAILED_TEST $id $t"; panic_of "$OUT/mut-$id.log" "$t" | sed "s/^/  PANIC $id /"; done
  join_() { sed -n "s/^tests::$1:://p" <<<"$failed" | tr '\n' ',' | sed 's/,$//'; }
  bypr=$(join_ refusals); byrv=$(join_ review_pr863); other=$(grep -v -e '^tests::refusals::' -e '^tests::review_pr863::' <<<"$failed" | tr '\n' ',' | sed 's/,$//')
  if [ "$rc" = 101 ] && [ "$f" -ge 1 ] && [ "$ce" = 0 ]; then res=KILLED; elif [ "$rc" = 0 ] && [ "$f" = 0 ]; then res=SURVIVED; else res=ERROR; fi
  echo "MUTANT_RESULT $id $lines $res by_pr=${bypr:--} by_review=${byrv:--} other=${other:--}"
  case $expect in
    kill)
      [ "$res" = KILLED ] && [ "$bypr" = "$test" ] && [ -z "$other" ]; ok=$?
      [ "$ok" = 0 ] && k=$((k + 1)) || bad=$((bad + 1))
      check "$ok" "$id killed by its own PR test $test and by no other PR test" ;;
    earlier)
      [ "$res" = SURVIVED ]; ok=$?
      [ "$ok" = 0 ] && e=$((e + 1)) || bad=$((bad + 1))
      [ "$ok" = 0 ] && echo "OBS $id $lines: clause removed, all 60 tests still pass; $test shows the earlier check refusing first"
      check "$ok" "$id survives (earlier-refusal claim: removing the clause changes no outcome)" ;;
    review)
      [ "$res" = KILLED ] && [ -z "$bypr" ] && [ -z "$other" ] && grep -qx "$test" <<<"${byrv//,/$'\n'}"; ok=$?
      [ "$ok" = 0 ] && x=$((x + 1)) || bad=$((bad + 1))
      [ "$ok" = 0 ] && echo "OBS $id $lines: no PR test kills it; review test $test does"
      check "$ok" "$id passes every PR test and is killed by review test $test" ;;
  esac
done <"$OUT/mutants.tsv"
git -C "$M" checkout -q -- "$LIB"; [ "$(git -C "$M" status --porcelain)" = " M $TS" ]; check $? "mut tree lib.rs restored to head"
echo "MUTANT_SUMMARY knockouts_killed_as_claimed=$k earlier_survived=$e extra_killed_by_review=$x unexpected=$bad"

echo; echo "### main + #863: the nine earlier-check claims again (types and pfusdc_proofs changed on main)"
MM=$(tree mutm); MH=$(git -C "$(tree m863)" rev-parse HEAD)   # the merge commit exists only in the m863 clone
git clone -q --no-checkout "$(tree m863)" "$MM" && git -C "$MM" checkout -q --detach "$MH"
[ "$(git -C "$MM" rev-parse HEAD)" = "$(git -C "$(tree m863)" rev-parse HEAD)" ]; check $? "mutm tree at the main + #863 merge $(git -C "$MM" rev-parse HEAD)"
[ "$(git -C "$MM" rev-parse "HEAD:$LIB")" = "$(git -C "$M" rev-parse "HEAD:$LIB")" ]; check $? "mutm: $LIB is the head blob (same mutants apply)"
cat "$HERE/review_tests.rs" "$HERE/review_tests_main.rs" >>"$MM/$TS"
echo "\$ baseline: unmutated mutm tree (cargo test ... -- --show-output)"
rc=$(crate_test mutm "$OUT/mutm-baseline.log" --show-output); read -r p f g b < <(totals "$OUT/mutm-baseline.log")
echo "BASELINE_MAIN rc=$rc passed=$p failed=$f"
lib_results "$OUT/mutm-baseline.log" | grep -E ' tests::review_pr863(_main)?::' | sed 's/^/REVIEW_TEST_MAIN /'
awk '/^---- tests::review_pr863(_main)?::[em][0-9]+_.* stdout ----$/ {t = $2} /^REVIEW_REFUSAL / && t {sub(/^tests::review_pr863(_main)?::/, "", t); print "EARLIER_MAIN " t ": " substr($0, 16); t = ""}' "$OUT/mutm-baseline.log"
[ "$rc" = 0 ] && [ "$p" = 62 ]; check $? "mutm baseline passes 62/62 (46 + 14 review + 2 main-only review tests)"
em=0
while IFS=$'\t' read -r id expect test lines file; do
  [ "$expect" = earlier ] || continue
  git -C "$MM" checkout -q -- "$LIB"
  python3 -I "$HERE/mutants.py" apply "$id" "$MM/$LIB"; ap=$?
  rc=$(crate_test mutm "$OUT/mutm-$id.log"); read -r p f g b < <(totals "$OUT/mutm-$id.log")
  failed=$(lib_results "$OUT/mutm-$id.log" | awk '$1 == "FAILED" {print $2}' | sed 's/^tests:://' | tr '\n' ',' | sed 's/,$//')
  if [ "$rc" = 0 ] && [ "$f" = 0 ]; then res=SURVIVED; elif [ "$rc" = 101 ]; then res=KILLED; else res=ERROR; fi
  echo "MUTANT_RESULT_MAIN $id $lines $res passed=$p failed=${failed:--}"
  [ "$ap" = 0 ] && [ "$res" = SURVIVED ]; ok=$?; [ "$ok" = 0 ] && em=$((em + 1))
  check "$ok" "$id survives on main + #863 too (all 62 tests pass with the clause removed)"
done <"$OUT/mutants.tsv"
git -C "$MM" checkout -q -- "$LIB"
echo "MUTANT_SUMMARY_MAIN earlier_survived=$em"
fi

if want 4; then
step "4. pinned citations: the PR's clause lines (lib.rs) and earlier checks (pfusdc_proofs, types)"
H=$(tree head)
while read -r line text; do
  cite head "$HEAD_" "$LIB" "$line" "$text"; check $? "$LIB:$line holds '$text'"
done <<'EOF'
469 witness.schema != PFTL_UNISWAP_RECEIPT_PROOF_WITNESS_SCHEMA_V1
472 witness.chain_id.is_empty()
473 witness.genesis_hash.is_empty()
474 witness.protocol_version == 0
475 witness.prior_checkpoint_block_id.is_empty()
476 witness.committee_epoch == 0
477 witness.committee.is_empty()
478 witness.committee.len() > MAX_COMMITTEE_MEMBERS
479 witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS
490 witness.schema != PFTL_UNISWAP_CHECKPOINT_PROOF_WITNESS_SCHEMA_V1
498 witness.chain_id.is_empty()
499 witness.protocol_version == 0
500 witness.committee_epoch == 0
501 witness.committee.is_empty()
502 witness.committee.len() > MAX_COMMITTEE_MEMBERS
503 witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS
514 step.committee_epoch == 0
515 step.committee.is_empty()
516 step.committee.len() > MAX_COMMITTEE_MEMBERS
517 step.next_committee.len() > MAX_COMMITTEE_MEMBERS
518 step.governance_payload_json.len() > 1_048_576
519 step.next_committee.is_empty() != (step.next_committee_epoch == 0)
520 step.governance_payload_json.is_empty() && !step.next_committee.is_empty()
295 if witness.receipt.receipt_hash
317 witness.receipt.state_after_hash != pftl_uniswap_route_state_hash(route)
290 finalized.committed_block.pftl_uniswap_receipt_root.as_ref() != Some(receipt_root)
273 let finalized = verify_pftl_finality_segment_at(
315 route.validate()?;
326 v2.route_schema_version != PFTL_UNISWAP_ROUTE_SCHEMA_V2
327 v2.outbound_verification_class != PFTL_UNISWAP_TRUST_CLASS_TRUSTLESS_FINALITY
328 v2.return_verification_class != PFTL_UNISWAP_TRUST_CLASS_BFT_CHECKPOINT
340 policy.issue_multiplier_bps < PFTL_UNISWAP_BPS_DENOMINATOR
341 policy.redeem_multiplier_bps > PFTL_UNISWAP_BPS_DENOMINATOR
342 policy.redeem_multiplier_bps == 0
343 || policy.issue_multiplier_bps
345 || policy.redeem_multiplier_bps
EOF
PF=crates/pfusdc_proofs/src/lib.rs; TY=crates/types/src/market_nav_asset_types.rs
while read -r file line text; do
  cite head "$HEAD_" "$file" "$line" "$text"; check $? "$file:$line holds '$text'"
done <<EOF
$PF 734 || committed.pftl_uniswap_receipt_root != header.pftl_uniswap_receipt_root
$TY 3006 if self.route_schema_version != PFTL_UNISWAP_ROUTE_SCHEMA_V2 || self.route_epoch == 0 {
$TY 3012 if self.outbound_verification_class != PFTL_UNISWAP_TRUST_CLASS_TRUSTLESS_FINALITY
$TY 3013 || self.return_verification_class != PFTL_UNISWAP_TRUST_CLASS_BFT_CHECKPOINT
$TY 2541 if self.issue_multiplier_bps < PFTL_UNISWAP_BPS_DENOMINATOR
$TY 2542 || self.redeem_multiplier_bps > PFTL_UNISWAP_BPS_DENOMINATOR
$TY 2543 || self.redeem_multiplier_bps == 0
$TY 2550 if self.issue_multiplier_bps
$TY 2552 || self.redeem_multiplier_bps
EOF
for f in "$PF" "$TY"; do
  echo "OBS $f differs between head and main: $(git -C "$H" diff --shortstat "$HEAD_" "$MAIN" -- "$f")"
done
git -C "$H" log --date=iso-strict-local --format='OBS main commit touching them: %H %cd %s' "$BASE..$MAIN" -- "$PF" "$TY"
echo "# the same earlier checks at main $MAIN (line numbers moved; L3016-3019 is new: a NATIVE_ONLY branch)"
while read -r file line text; do
  cite head "$MAIN" "$file" "$line" "$text"; check $? "main $file:$line holds '$text'"
done <<EOF
$PF 734 || committed.pftl_uniswap_receipt_root != header.pftl_uniswap_receipt_root
$TY 3010 if self.route_schema_version != PFTL_UNISWAP_ROUTE_SCHEMA_V2 || self.route_epoch == 0 {
$TY 3016 if self.outbound_verification_class == NATIVE_ONLY {
$TY 3017 if self.return_verification_class != NATIVE_ONLY || !self.export_entitlements.is_empty() {
$TY 3020 } else if self.outbound_verification_class != PFTL_UNISWAP_TRUST_CLASS_TRUSTLESS_FINALITY
$TY 3021 || self.return_verification_class != PFTL_UNISWAP_TRUST_CLASS_BFT_CHECKPOINT
$TY 2542 if self.issue_multiplier_bps < PFTL_UNISWAP_BPS_DENOMINATOR
$TY 2543 || self.redeem_multiplier_bps > PFTL_UNISWAP_BPS_DENOMINATOR
$TY 2544 || self.redeem_multiplier_bps == 0
$TY 2551 if self.issue_multiplier_bps
$TY 2553 || self.redeem_multiplier_bps
$TY 3189 if self.native_only() {
$TY 3203 return Err("native-only route has invalid supply or bridge state".into());
$TY 3271 v2.validate()?;
$TY 3272 if self.route_trust_class != v2.return_verification_class {
EOF
fi

if want 5; then
step "5. live node untouched"
AFTER=$(live_nodes)
echo "# live node containers (after):"; echo "${AFTER:-<none>}"
[ "$BEFORE" = "$AFTER" ]; check $? "postfiatd containers: same state, start time and restart count before and after"
fi

echo
echo "RESULT fails=$fails"
[ "$fails" = 0 ]
