#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #864 (kwandoletcher, "pftl_uniswap_proofs: test the
# 29 clauses that bind a mint packet to its export"): 30 new tests (29 clauses + 1 control) in mod bindings of
# crates/pftl_uniswap_proofs/src/tests.rs. The clauses live in crates/pftl_uniswap_proofs/src/lib.rs L305-381
# (unchanged by the PR). Sibling PR #863 adds 25 refusal tests to the same file (mod refusals).
# Scope: crate postfiat-pftl-uniswap-proofs only. No live network, no devnet, nothing pushed upstream; live
# postfiatd containers are only read (docker inspect), never exec'd. No keys or wallets are used.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir>
#   <postfiatl1v2 clone>  any clone of postfiatorg/postfiatl1v2 (missing pinned commits are fetched)
#   <scratch dir>         new or empty dir; one private clone per tree is made there ($1 is never modified)
# Env: STEPS="1 2 3 4 5" (default), MUTANTS="all" (dev only: e.g. "K01 X03").
# Cargo runs only in throwaway rust:1.95.0-bookworm containers (--rm, memory-capped, nice 15). Only the
# dependency fetch of step 1 uses the network; every build and test runs with --network none --offline.
# Trees (each its own clone):
#   base = 85c307b1 (PR base = merge base with main)   head = 6526b8be (PR head)
#   mut  = head + one mutants.py mutant at a time (lib.rs restored from git before each mutant)
#   m864 = main 81ce9a9f + PR #864           m864_863 = main + #864 + #863 (in that order)
#   m863_864 = main + #863 + #864 (other order; built only if its tree differs from m864_863)
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0. Recorded observations
# (predicted survivors, test changes) print as OBS lines.
set -uo pipefail
export TZ=UTC LC_ALL=C

BASE=85c307b1784b60bd532f203ed9c4a4119484ce99   # PR #864 base = merge base with main
HEAD_=6526b8be13634440d2029f9d5172f512bc6b5478  # PR #864 head
MAIN=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # postfiatl1v2 main (card pin)
P863=5d4ec17ba6a901c7df8de26df79804f6a0485f35   # sibling PR #863 head
UP=https://github.com/postfiatorg/postfiatl1v2.git
IMG=rust:1.95.0-bookworm
MEM=${MEM:-4500m}; CPUS=${CPUS:-3}; BUILD_JOBS=${BUILD_JOBS:-2}
CACHE=${PR864_CACHE:-$HOME/.cache/pr864}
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
tgt() { case $1 in base | head | mut) echo "$SCR/target-b" ;; *) echo "$SCR/target-m" ;; esac; }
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
crate_test() { # <tree> <log> [timeout s] : cargo test --locked -p PKG (offline); prints rc
  local t=$1 log=$2 sec=${3:-$MUT_TIMEOUT}
  find "$(tree "$t")/$CR/src" -name '*.rs' -exec touch {} +   # never reuse a binary built from another tree
  docker_c none "$t" -- timeout -k 30 "$sec" cargo test --locked --offline -p "$PKG" >"$log" 2>&1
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
  awk -v t="$2" '$0 == "---- " t " stdout ----" {on = 1; next} on && (/^---- / || /^failures:$/) {exit} on && NF' "$1" | head -6 | cut -c1-200
}
live_nodes() { # read-only: name, state, start time of local postfiatd containers (no exec)
  docker ps -a --filter name=postfiatd --format '{{.Names}}' | sort | while read -r c; do
    docker inspect -f '{{.Name}} {{.State.Status}} {{.State.StartedAt}} restarts={{.RestartCount}}' "$c"
  done
}
has_pins() { local c; for c in "$BASE" "$HEAD_" "$MAIN" "$P863"; do git -C "$1" cat-file -e "$c^{commit}" 2>/dev/null || return 1; done; }
clone_tree() { # <name> <commit>
  git clone -q --no-checkout "$REPO" "$(tree "$1")" &&
    { has_pins "$(tree "$1")" || git -C "$(tree "$1")" fetch -q "$UP" "$MAIN" pull/864/head pull/863/head; } &&
    git -C "$(tree "$1")" checkout -q --detach "$2"
}
merge_in() { # <tree> <commit> <label> : merge, print conflict hunks (if any), grade clean
  local G; G=$(tree "$1")
  echo "\$ git merge --no-ff --no-edit $2   ($3)"
  git -C "$G" -c user.name=review -c user.email=review@invalid merge --no-ff --no-edit "$2" >"$OUT/merge-$1-$3.log" 2>&1
  local rc=$?
  sed "s/^/MERGE $3 /" "$OUT/merge-$1-$3.log"
  git -C "$G" diff --name-only --diff-filter=U | sed "s/^/CONFLICT_FILE $3 /"
  git -C "$G" diff --diff-filter=U | grep -nE '^\+?(<<<<<<<|=======|>>>>>>>)' | sed "s/^/CONFLICT_HUNK $3 /"
  echo "MERGE_SUMMARY $3 rc=$rc conflict_files=$(git -C "$G" diff --name-only --diff-filter=U | wc -l)"
  [ "$rc" = 0 ] && [ -z "$(git -C "$G" diff --name-only --diff-filter=U)" ]
}
fresh_at() { # <tree> <commit>
  local G; G=$(tree "$1"); git clone -q --no-checkout "$(tree head)" "$G" && git -C "$G" checkout -q --detach "$2"
}

BEFORE=$(live_nodes)
NB=$OUT/bindings   # names of the PR's bindings tests (written in step 1)

if want 1; then
step "1. pins, scope, merges (main; main + #863 both orders), dependency fetch"
echo "# live node containers (before):"; echo "${BEFORE:-<none>}"
echo "steps: $STEPS mutants: $MUTANTS MEM=$MEM CPUS=$CPUS BUILD_JOBS=$BUILD_JOBS"
for f in review-run.sh mutants.py; do echo "sha256 review $f $(sha256sum <"$HERE/$f" | cut -d' ' -f1)"; done
git ls-remote "$UP" refs/pull/864/head refs/pull/863/head refs/heads/main | sed 's/^/ls-remote /'
clone_tree head "$HEAD_"; check $? "head tree at $HEAD_"
has_pins "$(tree head)"; check $? "head tree holds base, head, main and #863 head commits"
H=$(tree head)
MB=$(git -C "$H" merge-base "$HEAD_" "$MAIN"); echo "merge-base(head, main) = $MB"
[ "$MB" = "$BASE" ]; check $? "merge base of head and main is the pinned base"
MB3=$(git -C "$H" merge-base "$P863" "$MAIN"); echo "merge-base(#863, main) = $MB3"
git -C "$H" log --format='PR commit %H %s' "$BASE..$HEAD_"
git -C "$H" diff --numstat "$BASE" "$HEAD_" | sed 's/^/PR numstat /'
[ "$(git -C "$H" diff --name-only "$BASE" "$HEAD_")" = "$TS" ]; check $? "PR changes exactly one file: $TS"
grep -nE '^#\[cfg\(test\)\]$|^mod tests;$' "$H/$LIB" | sed "s|^|$LIB:|"
[ "$(sed -n '582p;583p' "$H/$LIB" | tr '\n' ' ')" = "#[cfg(test)] mod tests; " ]
check $? "$TS is compiled only under #[cfg(test)] ($LIB L582-583): the PR is test-only"
git -C "$H" diff -U0 "$BASE" "$HEAD_" -- "$TS" | grep -E '^@@' | sed 's/^/PR hunk /'
git -C "$H" diff "$BASE" "$HEAD_" -- "$TS" | grep -E '^-[^-]' | sed 's/^/PR removed /'
[ "$(git -C "$H" diff "$BASE" "$HEAD_" -- "$TS" | grep -cE '^-[^-]')" = 1 ]
check $? "the only removed line is the old resign_export signature (made pub(super) for mod bindings)"
for r in "$BASE" "$HEAD_" "$MAIN" "$P863"; do
  echo "sha256 $r $LIB $(git -C "$H" show "$r:$LIB" | sha256sum | cut -d' ' -f1)"
  echo "sha256 $r $TS $(git -C "$H" show "$r:$TS" | sha256sum | cut -d' ' -f1)"
done
[ "$(git -C "$H" rev-parse "$BASE:$LIB")" = "$(git -C "$H" rev-parse "$MAIN:$LIB")" ] &&
  [ "$(git -C "$H" rev-parse "$BASE:$LIB")" = "$(git -C "$H" rev-parse "$HEAD_:$LIB")" ]
check $? "$LIB is the same blob at base, head and main (the clauses under test did not move)"
git -C "$H" diff --stat "$BASE" "$MAIN" -- "$CR" | sed 's/^/main-vs-base crate /'
git -C "$H" show "$HEAD_:$TS" | python3 -I -c '
import re, sys
src = sys.stdin.read().split("\n")
start = next(i for i, l in enumerate(src) if l.startswith("mod bindings {"))
end = next(i for i in range(start + 1, len(src)) if src[i] == "}")
for i in range(start, end):
    if src[i].strip() == "#[test]":
        m = re.match(r"\s*fn (\w+)\(", src[i + 1])
        print(f"{m.group(1)} {i + 2}")
' >"$NB"
sed 's/^/BINDINGS_TEST /' "$NB"
[ "$(wc -l <"$NB")" = 30 ]; check $? "mod bindings holds 30 tests (29 clauses + 1 control)"
python3 -I "$HERE/mutants.py" check <(git -C "$H" show "$HEAD_:$LIB"); check $? "every mutant matches head lib.rs exactly once"
python3 -I "$HERE/mutants.py" list | awk -F'\t' '$1 ~ /^K/ {print $3}' | sort >"$OUT/ktests"
awk '{print $1}' "$NB" | grep -vx unchanged_export_is_accepted | sort >"$OUT/btests"
cmp -s "$OUT/ktests" "$OUT/btests"; check $? "the 29 knock-outs map one-to-one onto the 29 clause tests"
clone_tree base "$BASE"; check $? "base tree at $BASE"
fresh_at m864 "$MAIN"; check $? "m864 tree at main"
merge_in m864 "$HEAD_" pr864-onto-main; check $? "PR #864 merges onto main $MAIN with no conflict"
fresh_at m864_863 "$MAIN"; check $? "m864_863 tree at main"
merge_in m864_863 "$HEAD_" pr864-onto-main; check $? "#864 onto main (order A, step 1)"
merge_in m864_863 "$P863" pr863-onto-main+864; check $? "#863 then merges onto main + #864 with no conflict"
fresh_at m863_864 "$MAIN"; check $? "m863_864 tree at main"
merge_in m863_864 "$P863" pr863-onto-main; check $? "#863 onto main (order B, step 1)"
merge_in m863_864 "$HEAD_" pr864-onto-main+863; check $? "#864 then merges onto main + #863 with no conflict"
TA=$(git -C "$(tree m864_863)" rev-parse 'HEAD^{tree}'); TB=$(git -C "$(tree m863_864)" rev-parse 'HEAD^{tree}')
echo "MERGED tree m864_863=$TA m863_864=$TB"
for t in m864 m864_863 m863_864; do
  echo "MERGED $t head=$(git -C "$(tree "$t")" rev-parse HEAD) tree=$(git -C "$(tree "$t")" rev-parse 'HEAD^{tree}') $TS=$(git -C "$(tree "$t")" rev-parse "HEAD:$TS")"
done
[ "$TA" = "$TB" ]; check $? "both merge orders give the same tree (one build covers both)"
[ "$(git -C "$(tree m864)" diff --name-only "$MAIN" HEAD)" = "$TS" ]; check $? "m864 changes only $TS relative to main"
echo "m864_863 $TS #[test] count = $(grep -c '#\[test\]' "$(tree m864_863)/$TS")"
docker image inspect "$IMG" >/dev/null 2>&1; check $? "image $IMG present locally (never pulled by this script)"
echo "image id: $(docker image inspect -f '{{.Id}}' "$IMG" 2>/dev/null)"
cat "$H/rust-toolchain.toml"
for t in head m864; do
  docker_c bridge "$t" -- cargo fetch --locked >"$OUT/fetch-$t.log" 2>&1; check $? "cargo fetch --locked ($t)"
done
docker_c none head -- cargo --version; docker_c none head -- rustc --version
fi

if want 2; then
step "2. cargo test --locked -p $PKG at base, head, main + #864, main + #864 + #863 (card: 21 / 51 / 76)"
declare -A WANT=([base]=21 [head]=51 [m864]=51 [m864_863]=76)
for t in base head m864 m864_863; do
  echo "\$ cargo test --locked --offline -p $PKG   (tree $t, $(git -C "$(tree "$t")" rev-parse HEAD))"
  rc=$(crate_test "$t" "$OUT/test-$t.log")
  read -r p f g b < <(totals "$OUT/test-$t.log")
  grep -E '^test result:|Running |Doc-tests' "$OUT/test-$t.log" | sed "s/^/COUNT $t /"
  echo "TOTAL $t rc=$rc passed=$p failed=$f ignored=$g result_lines=$b"
  [ "$rc" = 0 ] && [ "$f" = 0 ] && [ "$p" = "${WANT[$t]}" ]; check $? "$t: rc 0, $p passed (want ${WANT[$t]}), 0 failed"
done
lib_results "$OUT/test-head.log" | grep ' tests::bindings::' | sed 's/^/HEAD_TEST /'
[ "$(lib_results "$OUT/test-head.log" | grep -c '^ok tests::bindings::')" = 30 ]; check $? "head: all 30 bindings tests ran and passed"
[ "$(lib_results "$OUT/test-m864_863.log" | grep -c '^ok tests::refusals::')" = 25 ]; check $? "m864_863: #863's 25 refusals tests pass next to #864's"
comm -13 <(lib_results "$OUT/test-base.log" | awk '{print $2}') <(lib_results "$OUT/test-head.log" | awk '{print $2}') >"$OUT/new-head"
sed 's/^/NEW_AT_HEAD /' "$OUT/new-head"
[ "$(grep -c '^tests::bindings::' "$OUT/new-head")" = 30 ] && [ "$(wc -l <"$OUT/new-head")" = 30 ]
check $? "head adds exactly the 30 bindings tests to base"
fi

if want 3; then
step "3. mutants: 29 clause knock-outs (condition -> false) + 4 extra (mutants.py), on the head tree"
M=$(tree mut); git clone -q --no-checkout "$(tree head)" "$M" && git -C "$M" checkout -q --detach "$HEAD_"
check $? "mut tree at $HEAD_"
python3 -I "$HERE/mutants.py" list >"$OUT/mutants.tsv"
if [ "$MUTANTS" != all ]; then
  awk -F'\t' -v s=" $MUTANTS " 'index(s, " " $1 " ")' "$OUT/mutants.tsv" >"$OUT/m.tmp" && mv "$OUT/m.tmp" "$OUT/mutants.tsv"
fi
echo "mutants: $(wc -l <"$OUT/mutants.tsv")"
echo "\$ baseline: unmutated mut tree"
rc=$(crate_test mut "$OUT/mut-baseline.log"); read -r p f g b < <(totals "$OUT/mut-baseline.log")
echo "BASELINE rc=$rc passed=$p failed=$f"
[ "$rc" = 0 ] && [ "$p" = 51 ]; check $? "mut tree baseline passes 51/51 before any mutant"
k=0; sv=0; nk=0
while IFS=$'\t' read -r id expect test desc; do
  echo; echo "### $id expect=$expect test=$test : $desc"
  git -C "$M" checkout -q -- "$LIB"
  python3 -I "$HERE/mutants.py" show "$id" "$M/$LIB" | sed "s/^/DIFF $id /"
  python3 -I "$HERE/mutants.py" apply "$id" "$M/$LIB"; ap=$?
  n=$(git -C "$M" diff --numstat | wc -l)
  [ "$ap" = 0 ] && [ "$n" = 1 ]; check $? "$id applied exactly once (only $LIB changed)"
  rc=$(crate_test mut "$OUT/mut-$id.log"); read -r p f g b < <(totals "$OUT/mut-$id.log")
  failed=$(lib_results "$OUT/mut-$id.log" | awk '$1 == "FAILED" {print $2}')
  echo "MUTANT_RUN $id rc=$rc passed=$p failed=$f compile_error=$(grep -c '^error\[' "$OUT/mut-$id.log")"
  for t in $failed; do echo "FAILED_TEST $id $t"; panic_of "$OUT/mut-$id.log" "$t" | sed "s/^/  PANIC $id /"; done
  if [ "$rc" = 101 ] && [ "$f" -ge 1 ] && [ "$(grep -c '^error\[' "$OUT/mut-$id.log")" = 0 ]; then res=KILLED; else res=SURVIVED; fi
  case $expect in
    kill)
      if [ "$test" = - ]; then [ "$res" = KILLED ]; ok=$?
      else grep -qx "tests::bindings::$test" <<<"$failed"; ok=$?; [ "$res" = KILLED ] || ok=1
        why=$(panic_of "$OUT/mut-$id.log" "tests::bindings::$test" | sed -n 2p)
        # shellcheck disable=SC2016  # literal backticks of the Rust panic text
        case $why in
          *'unwrap_err()` on an `Ok` value'*) echo "KILL_REASON $id $test: export ACCEPTED (no other clause refuses it)" ;;
          *) echo "KILL_REASON $id $test: other: ${why:-<none>}" ;;
        esac
      fi
      [ "$res" = KILLED ] && k=$((k + 1)) || nk=$((nk + 1))
      echo "MUTANT_RESULT $id $res by=$(tr '\n' ' ' <<<"$failed" | sed 's/ $//;s/ /,/g')"
      check "$ok" "$id killed${test:+ (expected killer: $test)}" ;;
    survive)
      [ "$res" = SURVIVED ] && sv=$((sv + 1))
      echo "MUTANT_RESULT $id $res (predicted survivor)"
      [ "$res" = SURVIVED ] && echo "OBS $id survives the PR's tests as predicted: $desc"
      [ "$rc" != 124 ] && [ "$rc" != 137 ]; check $? "$id ran to completion (rc $rc)" ;;
  esac
done <"$OUT/mutants.tsv"
git -C "$M" checkout -q -- "$LIB"; [ -z "$(git -C "$M" status --porcelain)" ]; check $? "mut tree restored to head"
echo "MUTANT_SUMMARY killed=$k not_killed=$nk predicted_survivors_survived=$sv"
fi

if want 4; then
step "4. assertion review: each bindings test, its change(s) and its assertion, at $HEAD_ $TS"
H=$(tree head)
git -C "$H" show "$HEAD_:$TS" | python3 -I -c '
import re, sys
src = sys.stdin.read().split("\n")
start = next(i for i, l in enumerate(src) if l.startswith("mod bindings {"))
end = next(i for i in range(start + 1, len(src)) if src[i] == "}")
i = start
while i < end:
    if src[i].strip() == "#[test]":
        name = re.match(r"\s*fn (\w+)\(", src[i + 1]).group(1)
        j = i + 2; body = []
        while src[j] != "    }":
            body.append((j + 1, src[j].strip())); j += 1
        how = "refused(" if any(s.startswith("refused(") for _, s in body) else "inline"
        msg = next((re.search(r"refused\((\w+)", s) or re.search(r"unwrap_err\(\), (\w+)\)", s)).group(1)
                   for _, s in body if "refused(" in s or "unwrap_err()" in s) if name != "unchanged_export_is_accepted" else "accepted"
        edits = [(n, s) for n, s in body if re.search(r"(?<![=!<>])=(?!=)|-=|\+=|\.push\(", s) and not s.startswith("let ")]
        print(f"TESTREVIEW {name} L{i + 2}-L{j + 1} via={how} expects={msg} edits={len(edits)}")
        for n, s in edits:
            print(f"  EDIT L{n} {s}")
        i = j
    i += 1
'
echo "# shared helpers and the exact-reason assertion:"
git -C "$H" show "$HEAD_:$TS" | grep -nE 'fn refused|assert_eq!\(input.verify\(\).unwrap_err\(\), message\)|fn seal|fn commit_digest|resign_export\(input|const (DEBIT|ROUTE|MINT)' | sed "s|^|$TS:|"
n=$(git -C "$H" show "$HEAD_:$TS" | sed -n '/^mod bindings {/,/^}/p' | grep -cE 'unwrap_err\(\), (message|MINT)\)')
echo "exact-message assertions in mod bindings: $n (1 in refused(), used by 26 tests, + 3 inline MINT asserts)"
[ "$n" = 4 ]; check $? "every refusal test asserts the exact refusal message (no is_err-only tests)"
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
