#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #695 ("Validate history checkpoints with the v2
# root after the storage activation", bradsbots), pinned head 5b14547 against base c845b06.
#   1. live-node guard (before): docker inspect of the validator and sentry node containers only;
#      anonymous clone, pins, PR state read anonymously
#   2. trees: head, base, red (= base + only the PR's test file), headp (= head + scratch probe appended)
#   3. sealed builds, sequentially, in EMPTY target dirs (throwaway rust:1.95.0-bookworm containers,
#      pr695-cargo.sh): every postfiat-node test target at head, then at base
#   4. GREEN: the PR's test on head; RED: base + only the test file, must fail BY ASSERTION
#   5. throwaway one-validator devnet (devnet.sh, real CLI, --network none) with the base and the head
#      postfiat-node binaries: exit codes of history-prune, status, verify-blocks, metrics
#   6. six head probes (probe/pr695_probe.rs, one expected-vs-actual line each, plus a control)
#   7. full postfiat-node test suite at head and at base: every test target; the lib tests in
#      fresh-process chunks (tests a killed chunk did not report are re-run alone); failure sets
#      diffed; every test in the difference re-run alone 3x at head and 3x at base
#   8. live-node guard (after), cleanup of target dirs
# Every test executable runs in a --network none container with the tree at /src (cwd crates/node)
# and a disk-backed /tmp. Nothing here touches a live node: no exec, stop or restart.
# Usage: review-run.sh <out-dir>   (prints to stdout; the caller tees it to a log; result tables go
#        to <out-dir>)   QUICK=1: steps 1-6 in full, step 7 on a sample (8 lib tests + the PR test and
#        one integration target; no src/main.rs, other bins or doc tests); used by fresh-clone.sh
# shellcheck disable=SC2016  # check ... eval '...' expressions expand when eval runs
set -uo pipefail
export TZ=UTC LC_ALL=C
HEAD_SHA=5b14547c74b64faeea2269c396fff714c4b1a562
BASE_SHA=c845b063211e3fe728813d6d34cfa17b9f028632
FIX=crates/node/src/history.rs
TF=crates/node/src/tests/replicated_state_activation.rs
PR_TEST=tests::replicated_state_activation::history_prune_after_storage_activation_keeps_the_checkpoint_readable
PROBE_TEST=tests::replicated_state_activation::pr695_probe::pr695_probe
# OOM-killed alone in a fresh 4 GB process at another head and base (PR #618 review, pft-ledger-stats
# reviews/pr618-prune-boundary/logs/05); not touched by this PR; skipped at head AND base, listed below
SKIP_TEST=tests::asset_orchard_sound_circuits_cutover_tests::builders_batch_wrappers_and_real_proof_differential_switch_at_cutover_height
QUICK=${QUICK:-0}
CHUNK=50
THREADS=2
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=$(mkdir -p "$1" && cd "$1" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr695rec.XXXXXX"); chmod 755 "$WORK"
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
CARGO="$HERE/pr695-cargo.sh"
IMG=rust:1.95.0-bookworm
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
quiet() { grep --line-buffered -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading |Fresh )'; }
tgt() { echo "pr695-rec-$STAMP-$1"; }
cargo_step() { # cargo_step <tree> <target-name> <log-name> <cargo args...>  (offline, --network none)
  local tree=$1 t=$2 name=$3 t0 rc; shift 3; t0=$(date +%s)
  echo "\$ PF_NET=none pr695-cargo.sh $tree $t $*"
  PF_NET=none "$CARGO" "$WORK/$tree" "$t" "$@" > "$WORK/$name.txt" 2>&1; rc=$?
  quiet < "$WORK/$name.txt" | grep -vE '^test .* \.\.\. ok$' | tail -n 40
  echo "# exit=$rc seconds=$(( $(date +%s) - t0 ))"
  return $rc
}
# exes <norun-log>: "target<TAB>exe" for every test executable cargo built
exes() { sed -nE 's#^ +Executable (unittests )?(\S+) \(/target/(\S+)\)$#\2\t\3#p' "$WORK/$1.txt"; }
exe_of() { awk -F'\t' -v t="$2" '$1 == t { print $2; exit }' "$WORK/exes-$1.tsv"; }
# ctest <label> <tree> <target-name> <exe> <threads> <args...>: one test process, fresh container
ctest() {
  local label=$1 tree=$2 t=$3 e=$4 th=$5 rc t0; shift 5; t0=$(date +%s)
  mkdir -p "$WORK/tmp-$label"; chmod 777 "$WORK/tmp-$label"
  timeout -k 10 10800 docker run --rm --network none --cpus 3 --memory 4g --memory-swap 4g \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e TMPDIR=/tmp -v "$WORK/tmp-$label:/tmp" \
    -v "$WORK/$tree:/src" -w /src/crates/node -v "$HOME/.cache/$t:/target" "$IMG" \
    "/target/$e" "$@" --test-threads "$th" > "$WORK/t-$label.txt" 2>&1
  rc=$?
  rm -rf "$WORK/tmp-$label"
  echo "$rc" > "$WORK/t-$label.rc"
  echo "# $label: exit=$rc seconds=$(( $(date +%s) - t0 ))"
}
# results <label>: "name<TAB>ok|FAILED|ignored" for every test line the process printed
results() { sed -nE 's/^test (\S+)( - should panic)? \.\.\. (ok|FAILED|ignored)(, .*)?$/\1\t\3/p' "$WORK/t-$1.txt"; }
live() {
  echo "# live node containers ($1): read-only docker inspect (no exec, stop or restart)"
  docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd | tee "$WORK/live-$1-validator.txt"
  ssh relay "docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry" </dev/null | tee "$WORK/live-$1-sentry.txt"
}
no_build_container() { [ -z "$(docker ps -q --filter ancestor="$IMG")" ]; }

echo "# task_cfb28 PR #695 review run start $(date -u +%FT%TZ) QUICK=$QUICK"
for f in review-run.sh pr695-cargo.sh devnet.sh probe/pr695_probe.rs; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
x nproc
x docker image inspect -f '{{.Id}} {{index .RepoDigests 0}}' "$IMG"
check "no other $IMG container running (one build/test container at a time)" no_build_container
[ "$FAILS" = 0 ] || { echo "# stop: preflight fails=$FAILS"; exit 1; }

echo "## 1. live-node guard (before), anonymous clone, pins, PR state"
live before
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/695/head:pr695
echo "# PR #695 branch tip now: $(git -C "$WORK/src" rev-parse pr695)"
check "pinned head $HEAD_SHA is the PR tip or in its history" git -C "$WORK/src" merge-base --is-ancestor "$HEAD_SHA" pr695
check "base $BASE_SHA = merge-base(head, origin/main)" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/695 > "$WORK/pr695.json"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("# anonymous api.github.com pulls/695: state=%s merged=%s head=%s base_ref=%s user=%s updated=%s" % (d["state"], d["merged"], d["head"]["sha"], d["base"]["ref"], d["user"]["login"], d["updated_at"]))' "$WORK/pr695.json"
check "PR #695 open, not merged" python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d["state"]=="open" and not d["merged"]))' "$WORK/pr695.json"
x git -C "$WORK/src" log --format='%H %cI %an %s' "$BASE_SHA..$HEAD_SHA"
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"
check "the PR changes exactly $FIX and $TF" [ "$(git -C "$WORK/src" diff --name-only "$BASE_SHA" "$HEAD_SHA" | tr '\n' ' ')" = "$FIX $TF " ]

echo "## 2. trees"
x git -C "$WORK/src" worktree add -q --detach "$WORK/head" "$HEAD_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/base" "$BASE_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/red" "$BASE_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/headp" "$HEAD_SHA"
echo "# red = base + only the PR's test file (the fix in $FIX stays at base)"
x git -C "$WORK/red" checkout "$HEAD_SHA" -- "$TF"
x git -C "$WORK/red" status --short
x git -C "$WORK/red" diff --cached --numstat "$BASE_SHA"
echo "# red: $TF blob $(git -C "$WORK/red" hash-object "$TF"), head blob $(git -C "$WORK/src" rev-parse "$HEAD_SHA:$TF")"
echo "# red: $FIX blob $(git -C "$WORK/red" hash-object "$FIX"), base blob $(git -C "$WORK/src" rev-parse "$BASE_SHA:$FIX")"
check "red differs from base only in $TF" [ "$(git -C "$WORK/red" diff --cached --name-only "$BASE_SHA")" = "$TF" ]
check "red $TF == head blob" [ "$(git -C "$WORK/red" hash-object "$TF")" = "$(git -C "$WORK/src" rev-parse "$HEAD_SHA:$TF")" ]
check "red $FIX == base blob (fix absent)" [ "$(git -C "$WORK/red" hash-object "$FIX")" = "$(git -C "$WORK/src" rev-parse "$BASE_SHA:$FIX")" ]
echo "# headp = head + the scratch probe appended to $TF (unpushed)"
cat "$HERE/probe/pr695_probe.rs" >> "$WORK/headp/$TF"
x git -C "$WORK/headp" diff --numstat
check "probe is a pure append ($(wc -l < "$HERE/probe/pr695_probe.rs") lines, 0 deletions)" \
  [ "$(git -C "$WORK/headp" diff --numstat | cut -f1,2)" = "$(wc -l < "$HERE/probe/pr695_probe.rs")	0" ]
x git -C "$WORK/head" status --short
x git -C "$WORK/base" status --short
x cat "$WORK/head/rust-toolchain.toml"
check "rust-toolchain.toml identical at base and head" cmp -s "$WORK/head/rust-toolchain.toml" "$WORK/base/rust-toolchain.toml"

echo "## 3. sealed builds: dependency fetch (network), then every test target offline in an EMPTY target dir, head then base"
for v in head base red headp; do
  if [ "$QUICK" = 1 ] && [ -d "${QUICK_SEED:-/nonexistent}/$v" ]; then
    echo "# QUICK: target $v seeded from $QUICK_SEED/$v"; mkdir -p "$HOME/.cache/$(tgt "$v")"; cp -a "$QUICK_SEED/$v/." "$HOME/.cache/$(tgt "$v")/"
  else
    check "target dir for $v does not exist yet" [ ! -e "$HOME/.cache/$(tgt "$v")" ]
  fi
done
echo "\$ [container, mounted rustup home, cwd = head tree] rustc -Vv; cargo -V"
docker run --rm --network none --user "$(id -u):$(id -g)" -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e PATH=/usr/local/cargo/bin:/usr/bin:/bin \
  -v "$HOME/.cache/l1v2-rustup:/rustup:ro" -v "$HOME/.cache/l1v2-cargo:/cargo:ro" -v "$WORK/head:/src:ro" -w /src "$IMG" \
  sh -c 'rustc -Vv && cargo -V'; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1))
for v in head base; do
  echo "\$ pr695-cargo.sh $v $(tgt "$v") fetch --locked"
  "$CARGO" "$WORK/$v" "$(tgt "$v")" fetch --locked > "$WORK/fetch-$v.txt" 2>&1; rc=$?
  echo "# exit=$rc"; [ $rc = 0 ] || { FAILS=$((FAILS + 1)); tail -n 5 "$WORK/fetch-$v.txt"; }
done
SEL=()
# QUICK: the lib and one integration target (an integration target makes cargo build the postfiat-node binary too)
[ "$QUICK" = 1 ] && SEL=(--lib --test wallet_test_vector_redaction)
for v in head base; do
  cargo_step "$v" "$(tgt "$v")" "norun-$v" test --locked -p postfiat-node --no-run "${SEL[@]}" || FAILS=$((FAILS + 1))
  exes "norun-$v" > "$WORK/exes-$v.tsv"
  echo "# $v test executables: $(wc -l < "$WORK/exes-$v.tsv")"
  check "$v: cargo compiled postfiat-node in this target dir" grep -q '^ *Compiling postfiat-node ' "$WORK/norun-$v.txt"
  check "$v: lib test executable present" [ -n "$(exe_of "$v" src/lib.rs)" ]
  check "$v: postfiat-node binary built" [ -x "$HOME/.cache/$(tgt "$v")/debug/postfiat-node" ]
  echo "# $v postfiat-node binary sha256 $(sha256sum "$HOME/.cache/$(tgt "$v")/debug/postfiat-node" | cut -c1-64)"
done
cp "$WORK/exes-head.tsv" "$OUT/exes-head.tsv"; cp "$WORK/exes-base.tsv" "$OUT/exes-base.tsv"
echo "\$ diff <(cut -f1 exes-head.tsv) <(cut -f1 exes-base.tsv)   (same test targets at head and base)"
diff <(cut -f1 "$WORK/exes-head.tsv") <(cut -f1 "$WORK/exes-base.tsv"); rc=$?; echo "# exit=$rc"
check "head and base build the same set of test targets" [ "$rc" = 0 ]
[ "$FAILS" = 0 ] || { echo "# stop: fails=$FAILS after the builds"; echo "# task_cfb28 PR #695 review run end $(date -u +%FT%TZ) fails=$FAILS"; exit 1; }

echo "## 4. RED/GREEN: $PR_TEST"
ctest green head "$(tgt head)" "$(exe_of head src/lib.rs)" 1 "$PR_TEST" --exact
grep -E '^test |^test result:' "$WORK/t-green.txt"
check "GREEN: head exit 0, 1 passed, 0 failed" eval '[ "$(cat "$WORK/t-green.rc")" = 0 ] && grep -q "^test result: ok. 1 passed; 0 failed" "$WORK/t-green.txt"'
cargo_step red "$(tgt red)" norun-red test --locked -p postfiat-node --lib --no-run || FAILS=$((FAILS + 1))
check "red: cargo compiled postfiat-node in its own target dir" grep -q '^ *Compiling postfiat-node ' "$WORK/norun-red.txt"
RED_EXE=$(exes norun-red | awk -F'\t' '$1 == "src/lib.rs" { print $2 }')
ctest red red "$(tgt red)" "$RED_EXE" 1 "$PR_TEST" --exact
grep -E '^test |^test result:|panicked at|state root mismatch' "$WORK/t-red.txt" | cut -c1-300
check "RED: base + test file exit 101, 0 passed, 1 failed" eval '[ "$(cat "$WORK/t-red.rc")" = 101 ] && grep -q "^test result: FAILED. 0 passed; 1 failed" "$WORK/t-red.txt"'
check "RED fails at runtime inside the PR test (panic at $TF:4371, .expect(\"prune after storage activation\") on 'history checkpoint state root mismatch'), not a compile error" \
  eval 'grep -q "panicked at $TF:4371:" "$WORK/t-red.txt" && grep -q "prune after storage activation: .*history checkpoint state root mismatch" "$WORK/t-red.txt"'
rm -rf "${HOME:?}/.cache/$(tgt red)"

echo "## 5. throwaway one-validator devnet (real CLI), base binary then head binary"
for v in base head; do
  mkdir -p "$WORK/dn-$v"; chmod 777 "$WORK/dn-$v"
  echo "\$ [container --network none, binary + this folder read-only] devnet.sh $v"
  timeout -k 10 1200 docker run --rm --network none --cpus 2 --memory 3g --memory-swap 3g --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$HOME/.cache/$(tgt "$v")/debug/postfiat-node:/b/postfiat-node:ro" -v "$HERE:/h:ro" -v "$WORK/dn-$v:/w" "$IMG" \
    bash /h/devnet.sh "$v" 2>&1 | sed "s/^/[$v] /" | tee "$WORK/dn-$v.out"
  echo "# devnet $v exit=${PIPESTATUS[0]}"
  cp "$WORK/dn-$v/rows.tsv" "$OUT/devnet-$v.tsv"
done
row() { awk -F'\t' -v c="$2" '$2 == c { print $3 }' "$OUT/devnet-$1.tsv"; }
for c in history-prune status verify-blocks metrics; do
  echo "DEVNET $c base_exit=$(row base "$c") head_exit=$(row head "$c")"
  check "devnet $c: base exit 1, head exit 0" [ "$(row base "$c")/$(row head "$c")" = "1/0" ]
done
# shellcheck disable=SC2016  # awk programs
base_errs_named() { [ "$(awk -F'\t' 'NR > 1 && $3 != 0' "$OUT/devnet-base.tsv" | grep -c 'history checkpoint state root mismatch')" = 4 ]; }
# shellcheck disable=SC2016  # awk programs
setup_ok() { [ "$(awk -F'\t' 'FNR > 1 && $2 !~ /^(history-prune|status|verify-blocks|metrics)$/ && $3 != 0' "$OUT/devnet-base.tsv" "$OUT/devnet-head.tsv" | wc -l)" = 0 ] \
  && [ "$(awk -F'\t' 'FNR > 1' "$OUT/devnet-base.tsv" "$OUT/devnet-head.tsv" | wc -l)" = 30 ]; }
check "devnet base: the 4 failing calls (and only they) name 'history checkpoint state root mismatch'" base_errs_named
check "devnet setup (init x2, 3 transfer + apply, status-pre, handoff, can-prune) exit 0 on base and head, 15 rows each" setup_ok
check "devnet head: block height 3 and state root unchanged by the prune" grep -q '^\[head\] # after prune: block_height=3 state_root_equal_before=True$' "$WORK/dn-head.out"

echo "## 6. head probes (probe/pr695_probe.rs appended to $TF in the headp tree)"
cargo_step headp "$(tgt headp)" norun-headp test --locked -p postfiat-node --lib --no-run || FAILS=$((FAILS + 1))
check "headp: cargo compiled postfiat-node in its own target dir" grep -q '^ *Compiling postfiat-node ' "$WORK/norun-headp.txt"
P_EXE=$(exes norun-headp | awk -F'\t' '$1 == "src/lib.rs" { print $2 }')
ctest probe headp "$(tgt headp)" "$P_EXE" 1 "$PROBE_TEST" --exact --nocapture
grep -o 'PROBE .*' "$WORK/t-probe.txt"; grep -E '^test result:' "$WORK/t-probe.txt"
check "probe: exit 0, 1 passed" eval '[ "$(cat "$WORK/t-probe.rc")" = 0 ] && grep -q "^test result: ok. 1 passed; 0 failed" "$WORK/t-probe.txt"'
probe_ok() { local l; l=$(grep -o 'PROBE .*' "$WORK/t-probe.txt" | grep -F "PROBE $1 expected=")
  [ "$(printf '%s\n' "$l" | grep -c .)" = 1 ] && [[ $l == *" ok" ]]; }
for p in 'P1-prune(act=2,to=2)' P1-readable 'P2-prune(act=3,to=2)' P2-readable 'P3-6-setup-prune(act=1,to=2)' P3-5-control-unmodified \
         P3-v1-root-above-activation P4-empty-ordered-batches P5-tampered-root P6-reprune-removes-nothing P6-checkpoint-unchanged P6-readable; do
  check "probe $p: one line, expected = actual" probe_ok "$p"
done
check "probe: 12 graded lines, failures=0" eval '[ "$(grep -o "PROBE .*" "$WORK/t-probe.txt" | grep -cE " (ok|FAIL)$")" = 12 ] && grep -q "PROBE RESULT failures=0" "$WORK/t-probe.txt"'
rm -rf "${HOME:?}/.cache/$(tgt headp)"

echo "## 7. full postfiat-node test suite at head and at base (chunks of $CHUNK, $THREADS test threads, --cpus 3, 4 GB, --network none)"
echo "# skipped at head AND base (OOM-killed alone at 4 GB in the PR #618 review): $SKIP_TEST"
suite() { # suite <rev>: every test target of the rev; results -> $OUT/results-<rev>.tsv (target, name, status)
  # every target is listed and run in chunks of $CHUNK names, each chunk a fresh test process (one process for
  # all of src/main.rs was OOM-killed at 4 GB in the dry run); tests a killed chunk did not report run alone
  local v=$1 t e tg k n names missing i last lst
  t=$(tgt "$v"); : > "$WORK/res-$v.tsv"; : > "$OUT/groups-$v.tsv"; : > "$OUT/listed-$v.tsv"
  while IFS=$'\t' read -r tg e; do
    lst="$WORK/list-$v-${tg//\//_}.txt"
    echo "\$ [container --network none] /target/$e --list --format terse   ($tg)"
    docker run --rm --network none --user "$(id -u):$(id -g)" -v "$HOME/.cache/$t:/target:ro" "$IMG" "/target/$e" --list --format terse \
      2>/dev/null </dev/null | sed -n 's/: test$//p' | grep -vxF "$SKIP_TEST" > "$lst"
    if [ "$QUICK" = 1 ] && [ "$tg" = src/lib.rs ]; then
      { head -n 8 "$lst"; grep -xF "$PR_TEST" "$lst"; } | sort -u > "$lst.q"; mv "$lst.q" "$lst"
    fi
    sed "s#^#$tg\t#" "$lst" >> "$OUT/listed-$v.tsv"
    echo "# $v $tg: $(wc -l < "$lst") tests listed"
    rm -f "$WORK/chunk-$v-"*
    split -l "$CHUNK" -d -a 2 "$lst" "$WORK/chunk-$v-"
    for k in "$WORK/chunk-$v-"*; do
      [ -s "$k" ] || continue
      mapfile -t names < "$k"; n=${#names[@]}
      local lab="${tg//\//_}-${k##*-}-$v"
      echo "\$ [fresh process] /target/$e <$n names of $tg chunk ${k##*-}> --exact --test-threads $THREADS"
      ctest "$lab" "$v" "$t" "$e" "$THREADS" "${names[@]}" --exact </dev/null
      grep -E '^test .* \.\.\. FAILED$' "$WORK/t-$lab.txt" | tail -n 12
      printf '%s\t%s\t%s\t%s\n' "$lab" "$tg" "$n" "$(cat "$WORK/t-$lab.rc")" >> "$OUT/groups-$v.tsv"
      results "$lab" | sed "s#^#$tg\t#" >> "$WORK/res-$v.tsv"
      mapfile -t missing < <(comm -23 <(sort -u "$k") <(results "$lab" | cut -f1 | sort -u))
      i=0
      for name in "${missing[@]}"; do
        i=$((i + 1)); last="$lab-alone-$i"
        echo "# $lab: no result for $name -> alone, 1 thread"
        ctest "$last" "$v" "$t" "$e" 1 "$name" --exact </dev/null
        grep -E '^test .* \.\.\. |^test result:' "$WORK/t-$last.txt" | tail -n 3
        printf '%s\t%s\t%s\t%s\n' "$last" "$tg" 1 "$(cat "$WORK/t-$last.rc")" >> "$OUT/groups-$v.tsv"
        results "$last" | sed "s#^#$tg\t#" >> "$WORK/res-$v.tsv"
      done
    done
  done < "$WORK/exes-$v.tsv"
  if [ "$QUICK" != 1 ]; then
    cargo_step "$v" "$t" "doc-$v" test --locked -p postfiat-node --doc
    echo "$?" > "$WORK/doc-$v.rc"
    sed -nE 's/^test (.+) \.\.\. (ok|FAILED|ignored)(, .*)?$/\1\t\2/p' "$WORK/doc-$v.txt" | sed 's#^#doc\t#' >> "$WORK/res-$v.tsv"
    grep -E '^test result:' "$WORK/doc-$v.txt"
  else echo 0 > "$WORK/doc-$v.rc"; fi
  python3 -I - "$WORK/res-$v.tsv" "$OUT/results-$v.tsv" <<'EOF'
import sys
st = {}
for l in open(sys.argv[1]):
    t, n, r = l.rstrip("\n").split("\t")
    # child re-runs of a test binary print the same name again: FAILED wins, then ok
    if st.get((t, n)) != "FAILED" and not (st.get((t, n)) == "ok" and r == "ignored"):
        st[(t, n)] = r
with open(sys.argv[2], "w") as f:
    for (t, n), r in sorted(st.items()):
        f.write(f"{t}\t{n}\t{r}\n")
EOF
  echo "# $v results: $(awk -F'\t' '{ c[$3]++ } END { printf "ok=%d FAILED=%d ignored=%d total=%d", c["ok"], c["FAILED"], c["ignored"], NR }' "$OUT/results-$v.tsv")"
  awk -F'\t' '$3 == "FAILED" { print "#   " v " FAILED [" $1 "] " $2 }' v="$v" "$OUT/results-$v.tsv"
}
for v in head base; do
  suite "$v"
  # shellcheck disable=SC2016  # awk program
  check "$v: every test process exited 0 or 101 (a killed chunk's unreported tests were re-run alone; those runs exited 0 or 101)" awk -F'\t' '
    $4 != 0 && $4 != 101 && $1 ~ /-alone-/ { bad++ } END { exit !(NR > 0 && bad == 0) }' "$OUT/groups-$v.tsv"
  check "$v: every listed test of every target has a result ($(wc -l < "$OUT/listed-$v.tsv") listed)" eval '[ -s "$OUT/listed-$v.tsv" ] && [ "$(comm -23 <(sort -u "$OUT/listed-$v.tsv") <(cut -f1,2 "$OUT/results-$v.tsv" | sort -u) | wc -l)" = 0 ]'
  check "$v: doc tests exit 0 or 101" eval '[ "$(cat "$WORK/doc-$v.rc")" = 0 ] || [ "$(cat "$WORK/doc-$v.rc")" = 101 ]'
  check "$v: the suite ran tests (ok > 0)" eval '[ "$(awk -F"\t" "\$3 == \"ok\"" "$OUT/results-$v.tsv" | wc -l)" -gt 0 ]'
done
check "the PR test passed inside the head suite" grep -qxF "src/lib.rs	$PR_TEST	ok" "$OUT/results-head.tsv"

echo "### failure-set diff (head vs base) and isolated re-runs of every difference"
awk -F'\t' '$3 == "FAILED" { print $1 "\t" $2 }' "$OUT/results-head.tsv" | sort > "$OUT/failed-head.tsv"
awk -F'\t' '$3 == "FAILED" { print $1 "\t" $2 }' "$OUT/results-base.tsv" | sort > "$OUT/failed-base.tsv"
comm -23 "$OUT/failed-head.tsv" "$OUT/failed-base.tsv" > "$OUT/head-only-failures.tsv"
comm -13 "$OUT/failed-head.tsv" "$OUT/failed-base.tsv" > "$OUT/base-only-failures.tsv"
echo "DIFF failing head=$(wc -l < "$OUT/failed-head.tsv") base=$(wc -l < "$OUT/failed-base.tsv") both=$(comm -12 "$OUT/failed-head.tsv" "$OUT/failed-base.tsv" | wc -l) head_only=$(wc -l < "$OUT/head-only-failures.tsv") base_only=$(wc -l < "$OUT/base-only-failures.tsv")"
sed 's/^/  BOTH /' <(comm -12 "$OUT/failed-head.tsv" "$OUT/failed-base.tsv")
sed 's/^/  HEAD-ONLY /' "$OUT/head-only-failures.tsv"; sed 's/^/  BASE-ONLY /' "$OUT/base-only-failures.tsv"
: > "$OUT/isolated-reruns.tsv"
cat "$OUT/head-only-failures.tsv" "$OUT/base-only-failures.tsv" | while IFS=$'\t' read -r tg name; do
  for v in head base; do
    e=$(exe_of "$v" "$tg"); passed=0; ran=0
    if [ "$tg" = doc ] || [ -z "$e" ]; then echo "# $name: no $v executable for $tg"; printf '%s\t%s\t%s\tn/a\n' "$tg" "$name" "$v" >> "$OUT/isolated-reruns.tsv"; continue; fi
    for k in 1 2 3; do
      ctest "iso-$v-$k" "$v" "$(tgt "$v")" "$e" 1 "$name" --exact </dev/null
      if grep '^test result: ' "$WORK/t-iso-$v-$k.txt" | tail -n 1 | grep -q '^test result: ok. 1 passed; 0 failed'; then passed=$((passed + 1)); fi
      grep -q '^test result: ' "$WORK/t-iso-$v-$k.txt" && ran=$((ran + 1))
    done
    echo "# isolated $v [$tg] $name passed $passed/3 (ran $ran/3)"
    printf '%s\t%s\t%s\t%s/3\n' "$tg" "$name" "$v" "$passed" >> "$OUT/isolated-reruns.tsv"
  done
done
echo "\$ cat isolated-reruns.tsv   (target, name, tree, isolated passes)"; cat "$OUT/isolated-reruns.tsv"
check "no failure introduced by the PR: no test fails 3/3 alone at head while passing 3/3 alone at base" python3 -I -c '
import sys, collections
r = collections.defaultdict(dict)
for l in open(sys.argv[1]):
    t, n, v, k = l.rstrip("\n").split("\t"); r[(t, n)][v] = k
sys.exit(any(d.get("head") == "0/3" and d.get("base") == "3/3" for d in r.values()))' "$OUT/isolated-reruns.tsv"

echo "## 8. live-node guard (after), cleanup"
live after
check "postfiatd not restarted/recreated during the run" cmp -s "$WORK/live-before-validator.txt" "$WORK/live-after-validator.txt"
check "postfiatd-sentry not restarted/recreated during the run" cmp -s "$WORK/live-before-sentry.txt" "$WORK/live-after-sentry.txt"
echo "# artifacts in the out dir:"; (cd "$OUT" && ls -1)
for v in head base red headp; do rm -rf "${HOME:?}/.cache/$(tgt "$v")"; done
rm -rf "$WORK"
echo "# task_cfb28 PR #695 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
