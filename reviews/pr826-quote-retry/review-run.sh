#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #826 (bradsbots, "escrow/nft/offer/asset fee quotes:
# retry past committed entries still listed", fixes #825): quote_checkpoint in crates/node/src/lifecycle_queries.rs,
# 13 new tests in crates/node/src/tests/fee_quote_pending_committed_payment.rs (7, always compiled) and
# fee_quote_pending_committed_root_control.rs (6, feature new-devnet-accounts), registered in lib_tests.rs.
# Scope: crate postfiat-node lib tests only. No live network, no devnet, nothing pushed upstream; live postfiatd
# containers are only read (docker inspect).
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir>
#   <postfiatl1v2 clone>  any clone of postfiatorg/postfiatl1v2 (missing pinned commits are fetched)
#   <scratch dir>         new or empty dir; one private clone per tree is made there ($1 is never modified)
# Env: STEPS="1 2 3 4 5 7" (default). Step 6 (full suites) stays available here (STEPS=6, SUITE_TREES="head merge"),
#      but the recorded full suites come from suite-run.sh (head and main+head side by side, within the test budget).
# Cargo runs only in throwaway rust:1.95.0-bookworm containers (--rm, memory-capped, nice 15). Only the
# dependency fetch of step 1 uses the network; every build and test runs with --network none --offline.
# Trees (each its own clone):
#   base  = 276b64cb (PR base = merge base with main); red = base + the PR's two test files + its three-line
#           lib_tests.rs registration (no production change)
#   head  = 976fd841 (PR head);  mut = head + one mutants.py mutant at a time
#   merge = main 81ce9a9f + head merged locally (git merge --no-ff, never pushed)
#   m823  = main + sibling PR #823 head ca1c408c + PR #826 head, merged in that order (local only)
# Target dirs: one for the base lineage (red, head, mut) and one for the main lineage (merge, m823). Every tree
# is mounted at /src, so before each build every .rs file under crates/node/src is touched: cargo then always
# recompiles postfiat-node from the mounted tree and never reuses a binary built from another tree.
# Profiles: "feat" = cargo test --features new-devnet-accounts --lib, "dbg" = cargo test --lib (default
# features); both are the debug profile with CARGO_PROFILE_DEV_DEBUG=0 (no debuginfo; with debuginfo the
# postfiat-node lib test crate was OOM-killed at a 4.5 GB cap on this host). It changes no code or test.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0. Observations that are recorded
# rather than graded (which tests fail at base, survivors) print as OBS lines.
set -uo pipefail
export TZ=UTC LC_ALL=C

BASE=276b64cbdb77b1e8acfc6445669561dc461f0d20   # PR #826 base = merge base with main
HEAD_=976fd84125543f303c5a42fc746fb287dc47bae7  # PR #826 head
MAIN=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # postfiatl1v2 main (card pin)
P823=ca1c408cf79106b59f341ed19a4559a50445955a   # sibling PR #823 head (card: merge together)
UP=https://github.com/postfiatorg/postfiatl1v2.git
IMG=rust:1.95.0-bookworm
MEM=${MEM:-4500m}; CPUS=${CPUS:-3}; BUILD_JOBS=${BUILD_JOBS:-2}
CACHE=${PR826_CACHE:-$HOME/.cache/pr826}
RUSTUP_DIR=$CACHE/rustup; CARGO_DIR=$CACHE/cargo
HERE=$(cd "$(dirname "$0")" && pwd)
F=crates/node/src/lifecycle_queries.rs
TP=crates/node/src/tests/fee_quote_pending_committed_payment.rs
TR=crates/node/src/tests/fee_quote_pending_committed_root_control.rs
LT=crates/node/src/lib_tests.rs
T823=crates/node/src/tests/transfer_fee_quote_pending_root_control.rs
PKG=postfiat-node
MP=tests::fee_quote_pending_committed_payment
MR=tests::fee_quote_pending_committed_root_control
M823=tests::transfer_fee_quote_pending_root_control
STEPS=${STEPS:-1 2 3 4 5 7}   # step 6 (full suites) is run by suite-run.sh
SUITE_TREES=${SUITE_TREES:-head merge}
SUITE_PROFILE=${SUITE_PROFILE:-dbg}
CHUNK=${CHUNK:-50}; CHUNK_TIMEOUT=${CHUNK_TIMEOUT:-7200}; ALONE_TIMEOUT=${ALONE_TIMEOUT:-1800}
MUTANTS=${MUTANTS:-all}                   # dev only: e.g. "M3 M7" (the at-least-6 check then fails)
SUITE_LIMIT=${SUITE_LIMIT:-0}             # dev only: run just the first N listed tests (0 = all)

[ $# -eq 2 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir>" >&2; exit 2; }
for tool in git docker python3 sha256sum grep awk sed sort comm split wc cmp; do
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
docker_c() { # <net> <tree> <workdir under /src> <env...> -- <cmd...>
  local net=$1 t=$2 wd=$3; shift 3
  local envs=()
  while [ "$1" != -- ]; do envs+=(-e "$1"); shift; done; shift
  mkdir -p "$(tgt "$t")/tmp"
  docker run --rm --network "$net" --cpus "$CPUS" --memory "$MEM" --memory-swap "$MEM" \
    --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e CARGO_TARGET_DIR=/target -e TMPDIR=/target/tmp \
    -e CARGO_BUILD_JOBS="$BUILD_JOBS" -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never -e CARGO_PROFILE_DEV_DEBUG=0 \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin "${envs[@]}" \
    -v "$RUSTUP_DIR:/rustup" -v "$CARGO_DIR:/cargo" -v "$(tgt "$t"):/target" -v "$(tree "$t"):/src" \
    -v "$OUT:/out" -w "/src$wd" "$IMG" nice -n 15 "$@"
}
cargo_c() { local net=$1 t=$2; shift 2; docker_c "$net" "$t" "" -- "$@"; }
pflags() { [ "$1" = feat ] && echo "--features new-devnet-accounts"; }
build() { # <tree> <feat|dbg> <log> : builds the lib test binary; prints "rc compiled_crate(0|1) binary-path-in-container"
  local t=$1 p=$2 log=$3 rc bin
  find "$(tree "$t")/crates/node/src" -name '*.rs' -exec touch {} +
  # shellcheck disable=SC2046
  cargo_c none "$t" cargo test --locked --offline -p "$PKG" $(pflags "$p") --lib --no-run >"$log" 2>&1; rc=$?
  bin=$(sed -n -E 's/.*Executable unittests src\/lib\.rs \((.*)\)$/\1/p' "$log" | tail -1)
  echo "$rc $(grep -c "Compiling $PKG v" "$log") /${bin#*/}"
}
runbin() { # <tree> <bin> -- <test args...> : run a built test binary (cwd = crate dir, as cargo does)
  local t=$1 b=$2; shift 3
  docker_c none "$t" /crates/node -- "$b" "$@"
}
runtimed() { # <tree> <bin> <seconds> <test args...> : like runbin, with a timeout INSIDE the container
  local t=$1 b=$2 sec=$3; shift 3        # (124 = timed out, 137 = killed, 101 = test failures)
  docker_c none "$t" /crates/node -- timeout -k 30 "$sec" "$b" "$@"
}
lib_results() { # <log...> : "<status> <name>" per test line (libtest may append ", <reason>" to ignored)
  sed -n -E 's/^test (.+) \.\.\. (ok|FAILED|ignored)(, .*)?$/\2 \1/p' "$@" | sort -k2
}
totals() { # <log> : passed failed ignored result_lines
  awk '/^test result:/ { for (i = 1; i <= NF; i++) { if ($(i) ~ /^passed;?$/) p += $(i-1);
         if ($(i) ~ /^failed;?$/) f += $(i-1); if ($(i) ~ /^ignored;?$/) g += $(i-1) } b++ }
       END { printf "%d %d %d %d\n", p, f, g, b }' "$1"
}
panic_of() { # <log> <test> : panic location + message printed for a failed test
  awk -v t="$2" '$0 == "---- " t " stdout ----" {on = 1; next} on && (/^---- / || /^failures:$/) {exit} on && NF' "$1" | head -6
}
names_of() { # <file at head> : test fn names after #[test]
  python3 -I -c 'import re, sys; print("\n".join(re.findall(r"#\[test\]\s*\nfn (\w+)", open(sys.argv[1]).read())))' "$1"
}
NAMES=$OUT/names   # "<module> <test>" for the 13 PR tests (written in step 1)
newtests() { # <tree> <bin> <label> <modules regex> : run the PR tests (+ #823's in m823) exact, one line each
  local t=$1 b=$2 label=$3 re=$4 args=() m n s
  while read -r m n; do args+=("$m::$n"); done < <(grep -E "^($re) " "$NAMES")
  runbin "$t" "$b" -- --exact "${args[@]}" --test-threads=1 >"$OUT/new-$label.log" 2>&1
  echo "NEW $label rc=$? totals(passed failed ignored lines)=$(totals "$OUT/new-$label.log")"
  grep -E "^($re) " "$NAMES" | while read -r m n; do
    s=$(lib_results "$OUT/new-$label.log" | awk -v x="$m::$n" '$2 == x {print $1}')
    echo "T $label ${s:-MISSING} $m::$n"
    [ "$s" = FAILED ] && panic_of "$OUT/new-$label.log" "$m::$n" | sed "s/^/  PANIC $label $n /"
  done
}
newtests_lines() { lib_results "$OUT/new-$1.log" | sed "s/^/T $1 /"; }
live_nodes() { # read-only: name, state, start time of local postfiatd containers (no exec)
  docker ps -a --filter name=postfiatd --format '{{.Names}}' | sort | while read -r c; do
    docker inspect -f '{{.Name}} {{.State.Status}} {{.State.StartedAt}} restarts={{.RestartCount}}' "$c"
  done
}
has_pins() { local c; for c in "$BASE" "$HEAD_" "$MAIN" "$P823"; do git -C "$1" cat-file -e "$c^{commit}" 2>/dev/null || return 1; done; }
clone_tree() { # <name> <commit>
  git clone -q --no-checkout "$REPO" "$(tree "$1")" &&
    { has_pins "$(tree "$1")" || git -C "$(tree "$1")" fetch -q "$UP" "$MAIN" pull/826/head pull/823/head; } &&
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
make_red() { # base tree -> red: the PR's two test files + its lib_tests.rs registration, no production change
  local B; B=$(tree base)
  git -C "$B" checkout -q -f --detach "$BASE" && git -C "$B" clean -qfd &&
    git -C "$B" show "$HEAD_:$TP" >"$B/$TP" && git -C "$B" show "$HEAD_:$TR" >"$B/$TR" &&
    git -C "$B" diff "$BASE" "$HEAD_" -- "$LT" | git -C "$B" apply -
}

BEFORE=$(live_nodes)
declare -A BIN

step "1. pins, environment, review-file hashes, merges (main; main + #823), dependency fetch"
echo "# live node containers (before):"; echo "${BEFORE:-<none>}"
echo "steps: $STEPS suite_trees: $SUITE_TREES suite_profile: $SUITE_PROFILE mutants: $MUTANTS MEM=$MEM CPUS=$CPUS BUILD_JOBS=$BUILD_JOBS"
for f in review-run.sh mutants.py; do echo "sha256 review $f $(sha256sum <"$HERE/$f" | cut -d' ' -f1)"; done
git ls-remote "$UP" refs/pull/826/head refs/pull/823/head refs/heads/main | sed 's/^/ls-remote /'
clone_tree head "$HEAD_"; check $? "head tree at $HEAD_"
has_pins "$(tree head)"; check $? "head tree holds base, head, main and #823 head commits"
H=$(tree head)
git -C "$H" update-ref refs/heads/review-main "$MAIN" && git -C "$H" update-ref refs/heads/review-head "$HEAD_" &&
  git -C "$H" update-ref refs/heads/review-823 "$P823"
check $? "local refs review-main, review-head, review-823 in the head tree"
REPO=$H   # later trees clone the head tree (all pins present, no further network)
clone_tree base "$BASE"; check $? "base tree at $BASE"
MB=$(git -C "$H" merge-base "$HEAD_" "$MAIN"); echo "merge-base(head, main) = $MB"
[ "$MB" = "$BASE" ]; check $? "merge base of head and main is the pinned base"
git -C "$H" log --format='PR commit %H %s' "$BASE..$HEAD_"
git -C "$H" diff --numstat "$BASE" "$HEAD_" | sed 's/^/PR numstat /'
[ "$(git -C "$H" diff --name-only "$BASE" "$HEAD_" | sort | tr '\n' ' ')" = "$(printf '%s\n' "$LT" "$F" "$TP" "$TR" | sort | tr '\n' ' ')" ]
check $? "PR changes exactly four files: $LT $F $TP $TR"
git -C "$H" diff -U0 "$BASE" "$HEAD_" -- "$LT" | grep -E '^[-+][^-+]' | sed 's/^/PR lib_tests /'
for f in "$F" "$TP" "$TR" "$LT"; do echo "sha256 head $f $(git -C "$H" show "$HEAD_:$f" | sha256sum | cut -d' ' -f1)"; done
: >"$NAMES"
for pair in "$MP $TP" "$MR $TR"; do   # "<module> <file>"
  git -C "$H" show "$HEAD_:${pair#* }" >"$OUT/t.rs"; names_of "$OUT/t.rs" | sed "s|^|${pair%% *} |" >>"$NAMES"
done
git -C "$H" show "$P823:$T823" >"$OUT/t.rs"; names_of "$OUT/t.rs" | sed "s|^|$M823 |" >"$OUT/names823"
sed 's/^/TESTNAME /' "$NAMES" "$OUT/names823"
[ "$(grep -c "^$MP " "$NAMES")" = 7 ] && [ "$(grep -c "^$MR " "$NAMES")" = 6 ] && [ "$(wc -l <"$OUT/names823")" = 7 ]
check $? "test counts: 7 in the payment file, 6 in the root-control file (PR #826), 7 in PR #823's file"
python3 -I "$HERE/mutants.py" check <(git -C "$H" show "$HEAD_:$F"); check $? "every mutant matches head exactly once"
G=$(tree merge); git clone -q --no-checkout "$H" "$G" && git -C "$G" checkout -q --detach "$MAIN"; check $? "merge tree at main"
merge_in merge "$HEAD_" pr826-onto-main; check $? "PR #826 head merges onto main $MAIN with no conflict"
G=$(tree m823); git clone -q --no-checkout "$H" "$G" && git -C "$G" checkout -q --detach "$MAIN"; check $? "m823 tree at main"
merge_in m823 "$P823" pr823-onto-main; check $? "PR #823 head merges onto main with no conflict"
merge_in m823 "$HEAD_" pr826-onto-main+823; check $? "PR #826 head then merges onto main + #823 with no conflict"
for t in merge m823; do
  echo "MERGED $t parents=$(git -C "$(tree "$t")" log -1 --format=%P) tree=$(git -C "$(tree "$t")" rev-parse 'HEAD^{tree}')"
  for f in "$F" "$TP" "$TR" "$LT"; do
    [ "$(git -C "$(tree "$t")" rev-parse "HEAD:$f")" = "$(git -C "$H" rev-parse "$HEAD_:$f")" ] && s="= head blob" || s="differs from head blob (auto-merged)"
    echo "MERGED $t $f $s"
  done
done
[ "$(git -C "$(tree merge)" diff --name-only "$MAIN" HEAD | sort | tr '\n' ' ')" = "$(printf '%s\n' "$LT" "$F" "$TP" "$TR" | sort | tr '\n' ' ')" ]
check $? "merge commit changes exactly the PR's four files relative to main"
N2=$(grep -c '"bad_sequence" | "bad_key_epoch" | "fee_too_low"' "$(tree m823)/$F")
echo "m823 $F: retry trigger lists = $N2 (transfer_fee_quote from #823 + quote_checkpoint from #826)"
grep -nE '"bad_sequence" \| "bad_key_epoch" \| "fee_too_low"|^fn quote_checkpoint|^pub fn transfer_fee_quote' "$(tree m823)/$F" | sed 's/^/m823 at /'
[ "$N2" = 2 ]; check $? "m823 keeps both retries (two trigger lists)"
docker image inspect "$IMG" >/dev/null 2>&1; check $? "image $IMG present locally (never pulled by this script)"
echo "image id: $(docker image inspect -f '{{.Id}}' "$IMG" 2>/dev/null)"
cat "$H/rust-toolchain.toml"
cmp -s "$(tree base)/Cargo.lock" "$H/Cargo.lock" && cmp -s "$(tree merge)/Cargo.lock" "$(tree m823)/Cargo.lock"
check $? "Cargo.lock identical within each target-dir lineage (base = head; merge = m823)"
for t in head merge; do
  cargo_c bridge "$t" cargo fetch --locked >"$OUT/fetch-$t.log" 2>&1; check $? "cargo fetch --locked ($t)"
done
cargo_c none head cargo --version; cargo_c none head rustc --version

if want 2; then
step "2. builds: lib test binaries (feat at head, red, merge, m823; dbg at head)"
read -r rc comp b < <(build head feat "$OUT/build-head-feat.log"); BIN[head-feat]=$b
echo "BUILD head feat rc=$rc compiled_$PKG=$comp bin=$b"; [ "$rc" = 0 ] && [ "$comp" -ge 1 ]; check $? "head feat lib test binary built"
fi

if want 3; then
step "3. the 13 new tests: green at head (feat; payment file also dbg), red tree, merge, m823 (+ #823's 7 tests)"
[ -n "${BIN[head-feat]:-}" ] || { read -r _ _ b < <(build head feat "$OUT/build-head-feat.log"); BIN[head-feat]=$b; }
newtests head "${BIN[head-feat]}" head-feat "$MP|$MR"
[ "$(newtests_lines head-feat | grep -cE "^T head-feat ok ($MP|$MR)::")" = 13 ]; check $? "head feat: all 13 new tests pass"
read -r rc comp b < <(build head dbg "$OUT/build-head-dbg.log"); echo "BUILD head dbg rc=$rc compiled_$PKG=$comp bin=$b"
[ "$rc" = 0 ] && [ "$comp" -ge 1 ]; check $? "head dbg (default features) lib test binary built"
newtests head "$b" head-dbg "$MP"
[ "$(newtests_lines head-dbg | grep -cE "^T head-dbg ok $MP::")" = 7 ]; check $? "head dbg: the 7 always-compiled payment tests pass"
runbin head "$b" -- --list --format terse 2>/dev/null | grep -c "^$MR::" | sed 's/^/head dbg root-control tests listed (expect 0, cfg feature): /'
make_red; check $? "red tree built (base + $TP + $TR + $LT registration)"
git -C "$(tree base)" status --short | sed 's/^/TREE red status /'
git -C "$(tree base)" diff --quiet "$BASE" -- "$F"; check $? "red tree: $F identical to base"
read -r rc comp b < <(build base feat "$OUT/build-red.log"); echo "BUILD red rc=$rc compiled_$PKG=$comp bin=$b"
[ "$rc" = 0 ] && [ "$comp" -ge 1 ]; check $? "red tree builds (crate recompiled)"
newtests base "$b" red "$MP|$MR" | tee "$OUT/red.panic"
n_ran=$(newtests_lines red | grep -cE "^T red (ok|FAILED) ($MP|$MR)::"); [ "$n_ran" = 13 ]; check $? "red: all 13 tests ran ($n_ran/13)"
# The three *_still_fails_* guards compare the quote error with the error for the gap/conflict entry listed alone;
# at base the quote stops at the committed entry first, so the guards fail there too (as in PR #823's red run).
while read -r m n; do
  s=$(newtests_lines red | awk -v x="$m::$n" '$4 == x {print $3}')
  case $n in *still_fails*) kind=guard ;; *) kind=fixed-behaviour ;; esac
  [ "$s" = FAILED ]; check $? "red: $kind test fails at base: $n"
done <"$NAMES"
git -C "$(tree base)" checkout -q -f --detach "$BASE"; git -C "$(tree base)" clean -qfd
for t in merge m823; do
  read -r rc comp b < <(build "$t" feat "$OUT/build-$t.log"); echo "BUILD $t feat rc=$rc compiled_$PKG=$comp bin=$b"
  [ "$rc" = 0 ] && [ "$comp" -ge 1 ]; check $? "$t feat lib test binary built"
  BIN[$t-feat]=$b
done
newtests merge "${BIN[merge-feat]}" merge "$MP|$MR"
[ "$(newtests_lines merge | grep -cE "^T merge ok ($MP|$MR)::")" = 13 ]; check $? "merge: all 13 new tests pass"
cat "$NAMES" "$OUT/names823" >"$OUT/names-all"; NAMES_SAVED=$NAMES; NAMES=$OUT/names-all
newtests m823 "${BIN[m823-feat]}" m823 "$MP|$MR|$M823"
NAMES=$NAMES_SAVED
[ "$(newtests_lines m823 | grep -cE "^T m823 ok ($MP|$MR)::")" = 13 ]; check $? "m823: all 13 PR #826 tests pass"
[ "$(newtests_lines m823 | grep -cE "^T m823 ok $M823::")" = 7 ]; check $? "m823: all 7 PR #823 tests pass"
fi

if want 4; then
step "4. quote_checkpoint mutants (mutants.py), each on head (feat); the 13 new tests"
M=$(tree mut)
[ -d "$M" ] || { git clone -q --no-checkout "$H" "$M" && git -C "$M" checkout -q --detach "$HEAD_"; }
python3 -I "$HERE/mutants.py" list | sed 's/^/MUTANT_DEF /'
nk=0; killed=0; ns=0; surv_ok=0
while IFS=$'\t' read -r -u 3 id expect _; do
  git -C "$M" checkout -q -f --detach "$HEAD_"
  python3 -I "$HERE/mutants.py" apply "$id" "$M/$F"; check $? "$id applied exactly once"
  git -C "$M" diff -U0 -- "$F" | grep -E '^(@@|[-+][^-+])' | sed "s/^/MUTANT $id /"
  read -r rc comp b < <(build mut feat "$OUT/build-$id.log")
  [ "$rc" = 0 ] && [ "$comp" -ge 1 ]; check $? "$id builds (crate recompiled, rc=$rc)"
  newtests mut "$b" "$id" "$MP|$MR" | sed "s/^/MUTANT_TEST /"
  kills=$(newtests_lines "$id" | awk '$3 == "FAILED" {print $4}')
  nkills=$(grep -c . <<<"$kills")
  for n in $kills; do echo "  KILLED_BY $id $n"; done
  v=SURVIVED; [ "$nkills" -gt 0 ] && v=KILLED
  echo "MUTANT_RESULT $id expect=$expect pr_tests_failed=$nkills -> $v"
  if [ "$expect" = survive ]; then ns=$((ns + 1)); [ "$v" = SURVIVED ] && surv_ok=$((surv_ok + 1))
  else nk=$((nk + 1)); [ "$v" = KILLED ] && killed=$((killed + 1)); fi
done 3< <(python3 -I "$HERE/mutants.py" list | awk -F'\t' -v m=" $MUTANTS " 'm == " all " || index(m, " " $1 " ")')
git -C "$M" checkout -q -f --detach "$HEAD_"
echo "MUTANTS predicted-kill total=$nk killed=$killed; predicted-survive total=$ns survived=$surv_ok"
[ $((nk + ns)) -ge 6 ]; check $? "at least 6 named mutants ($((nk + ns)))"
[ "$killed" = "$nk" ]; check $? "every predicted-kill mutant killed by a PR test ($killed/$nk)"
[ "$surv_ok" = "$ns" ]; check $? "every disclosed survivor survived as predicted ($surv_ok/$ns)"

step "4b. review probe T-M4 (probe_m4_test.rs appended to the head root-control file): head, then head + M4"
PN=$MR::probe_m4_committed_everyday_payment_after_committed_key_replacement
echo "probe sha256 $(sha256sum <"$HERE/probe_m4_test.rs" | cut -c1-64)"
for v in head M4; do
  git -C "$M" checkout -q -f --detach "$HEAD_"
  cat "$HERE/probe_m4_test.rs" >>"$M/$TR"; check $? "probe-$v: probe test appended to $TR"
  if [ "$v" = M4 ]; then python3 -I "$HERE/mutants.py" apply M4 "$M/$F"; check $? "probe-$v: M4 applied exactly once"; fi
  git -C "$M" diff --numstat | sed "s/^/PROBE_TREE $v numstat /"
  git -C "$M" diff -U0 -- "$F" | grep -E '^(@@|[-+][^-+])' | sed "s/^/PROBE_TREE $v /"
  read -r rc comp b < <(build mut feat "$OUT/build-probe-$v.log")
  [ "$rc" = 0 ] && [ "$comp" -ge 1 ]; check $? "probe-$v builds (crate recompiled, rc=$rc)"
  runbin mut "$b" -- --exact "$PN" --nocapture --test-threads=1 >"$OUT/probe-$v.log" 2>&1
  echo "PROBE_RUN $v rc=$?"
  P=$(grep -oE 'PROBE_M4 .*|test result: .*|panicked at .*' "$OUT/probe-$v.log")
  printf '%s\n' "$P" | sed "s/^/PROBE_OUT $v /"
  if [ "$v" = head ]; then
    grep -q 'PROBE_M4 quote=Err' <<<"$P"; check $? "probe-head: quote refused while the committed payment is listed"
    grep -q 'test result: ok. 1 passed; 0 failed' <<<"$P"; check $? "probe-head: probe test passes"
  else
    grep -q 'PROBE_M4 quote=Ok' <<<"$P"; check $? "probe-M4: quote accepted (the used-sequence payment was dropped)"
    grep -q 'test result: FAILED. 0 passed; 1 failed' <<<"$P"; check $? "probe-M4: probe test fails"
    v2=SURVIVED; grep -q 'test result: FAILED. 0 passed; 1 failed' <<<"$P" && v2=KILLED
    echo "MUTANT_RESULT M4 by=probe_T-M4 -> $v2"
  fi
done
git -C "$M" checkout -q -f --detach "$HEAD_"
fi

if want 5; then
step "5. code lines cited in the review (head, main, #823 head)"
cite() { # <commit> <file> <line> <fixed string expected on that line> <label>
  git -C "$H" show "$1:$2" | sed -n "${3}p" | grep -qF -- "$4"; check $? "$5: $(cut -c1-8 <<<"$1"):$2:$3 contains '$4'"
}
cite "$HEAD_" "$F" 3743 "fn quote_checkpoint(" "quote_checkpoint"
cite "$HEAD_" "$F" 3756 '"bad_sequence" | "bad_key_epoch" | "fee_too_low"' "#826 retry triggers"
cite "$HEAD_" "$F" 3769 "let mut pending = (*mempool.state).clone();" "retry edits a private copy of the snapshot state"
cite "$HEAD_" "$F" 3790 "pending_checkpoint(ledger, &pending, execution, stage)" "retry runs the private copy"
cite "$HEAD_" "$F" 3787 "if pending.len() == mempool.len() {" "nothing dropped -> first error unchanged"
cite "$HEAD_" "$F" 3784 ".is_some_and(|auth| tx.sequence <= auth.root_sequence());" "root control used = root sequence reached"
cite "$HEAD_" "$F" 3785 "keep(&tx.source, used, !tx.operation.is_key_edit())" "key edits not counted"
for l in 3571 3854 4011 4194; do cite "$HEAD_" "$F" "$l" "mempool.count(&options.source) - committed_for_source" "caller count"; done
cite "$HEAD_" "$F" 3504 "(std::sync::Arc::new(overlay), 0)" "asset root-control path keeps its own overlay"
cite "$MAIN" "$F" 3171 'if stale.code != "bad_sequence" {' "main transfer_fee_quote (#811) retries bad_sequence only"
cite "$P823" "$F" 3175 '"bad_sequence" | "bad_key_epoch" | "fee_too_low"' "#823 transfer_fee_quote triggers"
cite "$P823" "$F" 3182 "let mut pending = (*mempool.state).clone();" "#823 private copy"
cite "$P823" "$F" 3204 ".is_some_and(|auth| tx.sequence <= auth.root_sequence());" "#823 root-control rule"
cite "$P823" "$F" 3206 "if used && tx.source == options.from && !tx.operation.is_key_edit() {" "#823 count rule"
N=$(git -C "$H" show "$HEAD_:$F" | grep -c 'quote_checkpoint(')
echo "quote_checkpoint( occurrences at head: $N (1 definition + 4 callers)"
[ "$N" = 5 ]; check $? "quote_checkpoint defined once and called from 4 quotes"
fi

if want 6; then
step "6. full $PKG --lib suites ($SUITE_PROFILE), trees: $SUITE_TREES (fresh-process chunks of $CHUNK tests, 2 threads)"
# One process for the whole postfiat-node lib suite was OOM-killed on this class of host after ~3 h (build-up),
# so every chunk is a fresh process with an in-container timeout; a test without a result line after the chunks
# is re-run alone once; one that still has no result is listed (NORESULT).
echo "chunk=$CHUNK chunk_timeout=${CHUNK_TIMEOUT}s alone_timeout=${ALONE_TIMEOUT}s suite_limit=$SUITE_LIMIT"
for t in $SUITE_TREES; do
  s=$(date +%s); L=$OUT/full-$t-$SUITE_PROFILE; mkdir -p "$L"
  read -r rc comp b < <(build "$t" "$SUITE_PROFILE" "$L/build.log"); echo "BUILD $t $SUITE_PROFILE rc=$rc compiled_$PKG=$comp bin=$b"
  [ "$rc" = 0 ] && [ -n "$b" ]; check $? "$t $SUITE_PROFILE lib test binary ready"
  runbin "$t" "$b" -- --list --format terse >"$L/list.raw" 2>"$L/list.err"
  sed -n 's/: test$//p' "$L/list.raw" | sort >"$L/list"
  [ "$SUITE_LIMIT" -gt 0 ] && { head -n "$SUITE_LIMIT" "$L/list" >"$L/list.lim"; mv "$L/list.lim" "$L/list"; }
  NL=$(wc -l <"$L/list"); echo "LIST $t $SUITE_PROFILE tests=$NL"
  [ "$NL" -gt 0 ]; check $? "$t: test list not empty ($NL)"
  split -l "$CHUNK" -d -a 3 "$L/list" "$L/chunk-"
  for c in "$L"/chunk-[0-9][0-9][0-9]; do
    k=${c##*-}; mapfile -t names <"$c"; c0=$(date +%s)
    runtimed "$t" "$b" "$CHUNK_TIMEOUT" --exact --test-threads=2 "${names[@]}" >"$c.log" 2>&1 </dev/null; crc=$?
    echo "CHUNK $t $k tests=${#names[@]} rc=$crc results=$(lib_results "$c.log" | wc -l) took=$(( $(date +%s) - c0 ))s"
  done
  lib_results "$L"/chunk-[0-9][0-9][0-9].log >"$L/results"
  awk '{print $2}' "$L/results" | sort -u | comm -23 "$L/list" - >"$L/noresult"
  while read -r tn; do
    runtimed "$t" "$b" "$ALONE_TIMEOUT" --exact --test-threads=1 "$tn" >"$L/alone.log.tmp" 2>&1 </dev/null; arc=$?
    ast=$(lib_results "$L/alone.log.tmp" | awk '{print $1}'); echo "ALONE $t $tn -> ${ast:-no-result} rc=$arc"
    cat "$L/alone.log.tmp" >>"$L/alone.log"
  done <"$L/noresult"
  rm -f "$L/alone.log.tmp"
  [ -s "$L/noresult" ] && lib_results "$L/alone.log" >>"$L/results"
  sort -k2 -u "$L/results" -o "$L/results"
  awk '{print $2}' "$L/results" | comm -23 "$L/list" - >"$L/missing"
  P=$(grep -c '^ok ' "$L/results"); Fd=$(grep -c '^FAILED ' "$L/results"); G=$(grep -c '^ignored ' "$L/results")
  echo "FULL $t $SUITE_PROFILE listed=$NL passed=$P failed=$Fd ignored=$G rerun_alone=$(wc -l <"$L/noresult") no_result=$(wc -l <"$L/missing") took=$(( $(date +%s) - s ))s"
  sed "s/^/NORESULT $t /" "$L/missing"
  awk '$1 == "FAILED" {print $2}' "$L/results" | sed "s/^/FAILSET $t /"
  awk '$1 == "FAILED" {print $2}' "$L/results" | while read -r tn; do
    cat "$L"/chunk-[0-9][0-9][0-9].log "$L"/alone.log 2>/dev/null | awk -v t="$tn" '$0 == "---- " t " stdout ----" {on = 1; next}
      on && (/^---- / || /^failures:$/) {exit} on && NF' | head -2 | sed "s/^/  PANIC $t $tn /"
  done
  grep -E " ($MP|$MR)::" "$L/results" | sed "s/^/FULL_PR_TEST $t /"
  [ "$P" -gt 0 ]; check $? "$t: suite ran ($P passed)"
  grep -qE "^FAILED ($MP|$MR)::" "$L/results"; [ $? = 1 ]; check $? "$t: no PR #826 test fails in the full suite"
done
fi

step "7. live nodes untouched"
AFTER=$(live_nodes); echo "# live node containers (after):"; echo "${AFTER:-<none>}"
[ "$BEFORE" = "$AFTER" ]; check $? "live node containers unchanged (name, state, start time, restarts)"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
