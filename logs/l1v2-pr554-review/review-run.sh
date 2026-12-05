#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #554 ("new chain state engine,
# slice 1: standalone library"), limited to crates/state_engine: base cd48094 vs head 6286023.
#   1. anonymous clone of upstream; PR head and merge-base checked against the pins;
#      trial merge of the head into current main (no commit, scratch worktree)
#   2. base and head, each in its own EMPTY target dir, in a throwaway rust:1.95.0-bookworm
#      container (l1v2-cargo.sh: --rm, --cpus 2, --memory 4g): workspace metadata (the crate
#      is new at head) and `cargo build --locked -p postfiat-node --bin postfiat-node`
#   3. head: `cargo test --locked -p postfiat-state-engine`, `cargo fmt --all -- --check`,
#      `cargo clippy --locked -p postfiat-state-engine --all-targets --all-features -- -D warnings`
#   4. Part S vectors: the spec's own scripts/test-ledger-state-spec at 39e6a33 (the spec
#      revision the PR cites), then harness/ (`vectors`) through the engine vs the spec table
#      (vectors-compare.py) and the six section 6 recovery examples (`recovery`)
#   5. edge.py: SIGKILL at storage transitions + timer kills, truncation, bit flips,
#      read-only, ENOSPC, two processes (throwaway container, --network none, tmpfs);
#      plus a read-only bind mount of a prepared store (d2)
#   6. growth.py: the PR's growth example at 1,000,000 entries (1M leg only), host specs
#   7. live-node guard: the live validator/sentry are only read (docker inspect,
#      pft-integrity verify) before and after; no exec, stop or restart
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
HEAD_SHA=6286023085422ccc7853d669afab95df9a111e7a
BASE_SHA=cd480946c5ea48a96d1ca20aafbcfe77341dc210
SPEC_SHA=39e6a33704b2031d9c50bd37636798ed67d086ac
IMG=rust:1.95.0-bookworm
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=$HERE/l1v2-cargo.sh
WORK=$(mktemp -d "$HOME/.cache/pr554rec.XXXXXX")
chmod 755 "$WORK"
OUT=$WORK/out
mkdir -p "$OUT"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
# c <expect-rc> <name> <dir> <target-cache> <cargo args...>: cargo in the throwaway
# container; output also saved to $OUT/<name>.txt; third-party "Compiling" lines dropped
c() { local want=$1 name=$2 d=$3 t=$4; shift 4
  printf '$ [container %s, target %s] cargo' "${d##*/}" "$t"; printf ' %q' "$@"; printf '\n'
  "$RUNNER" "$d" "$t" "$@" 2>&1 | grep -vP '^ +(Compiling (?!postfiat)|Checking (?!postfiat)|Downloaded |Downloading )' | tee "$OUT/$name.txt"
  rc=${PIPESTATUS[0]}; echo "# exit=$rc (expected $want)"
  [ "$rc" = "$want" ] || FAILS=$((FAILS + 1)); return 0; }
# d <name> <docker args...> -- <command...>: throwaway container, no network, non-root
d() { local name=$1; shift; local args=(); while [ "$1" != -- ]; do args+=("$1"); shift; done; shift
  printf '$ [container, --network none%s]' "$(printf ' %q' "${args[@]}" | sed "s#$HOME#~#g")"; printf ' %q' "$@"; printf '\n'
  docker run --rm --network none --cpus 2 --memory 2g --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e PYTHONDONTWRITEBYTECODE=1 "${args[@]}" -w /tmp "$IMG" "$@" 2>&1 | tee "$OUT/$name.txt"
  rc=${PIPESTATUS[0]}; echo "# exit=$rc"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1)); return 0; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
echo "# task_00b7 PR #554 review run start $(date -u +%FT%TZ)"
for f in review-run.sh l1v2-cargo.sh harness-cargo.sh edge.py growth.py vectors-compare.py harness/Cargo.toml harness/Cargo.lock harness/src/main.rs; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
echo "== 0. host (the growth numbers below are from this shared machine)"
x uname -m
x grep PRETTY_NAME /etc/os-release
x bash -c "lscpu | grep -E '^(Model name|CPU\\(s\\)|Thread|Core|Socket|Hypervisor vendor|Virtualization type)'"
x bash -c "free -b | head -2"
x bash -c "findmnt -no FSTYPE,OPTIONS -T '$HOME/.cache' | sed 's/,commit.*//'; lsblk -dno NAME,ROTA,SIZE,MODEL | grep -v loop"
live before
echo "== 1. anonymous upstream clone"
cd "$WORK" || exit 2
x git clone -q https://github.com/postfiatorg/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git fetch -q origin pull/554/head:pr554 "$SPEC_SHA"
echo "# pr554 head=$(git rev-parse pr554) expected=$HEAD_SHA match=$([ "$(git rev-parse pr554)" = "$HEAD_SHA" ] && echo yes || echo NO)"
echo "# merge-base(origin/main, pr554)=$(git merge-base origin/main pr554) expected base=$BASE_SHA match=$([ "$(git merge-base origin/main pr554)" = "$BASE_SHA" ] && echo yes || echo NO)"
echo "# origin/main=$(git rev-parse origin/main)"
x git log --format='%H %s' "$BASE_SHA..$HEAD_SHA"
x git diff --shortstat "$BASE_SHA" "$HEAD_SHA"
x git diff --numstat "$BASE_SHA" "$HEAD_SHA" -- crates/state_engine Cargo.toml Cargo.lock .github scripts/test-state-engine-growth
x git worktree add -q --detach "$WORK/merge" origin/main
x git -C "$WORK/merge" -c user.name=review -c user.email=review@invalid merge --no-commit --no-ff -q "$HEAD_SHA"
echo "# trial merge into origin/main: staged files $(git -C "$WORK/merge" diff --cached --name-only | wc -l), unmerged paths $(git -C "$WORK/merge" diff --name-only --diff-filter=U | wc -l)"
x git -C "$WORK/merge" merge --abort
x git worktree remove --force "$WORK/merge"
x git worktree add -q --detach "$WORK/base" "$BASE_SHA"
x git worktree add -q --detach "$WORK/head" "$HEAD_SHA"
x git worktree add -q --detach "$WORK/spec" "$SPEC_SHA"
for rev in base head; do
  echo "== 2. $rev ($(git -C "$WORK/$rev" rev-parse HEAD)): workspace metadata + node build"
  tgt=pr554-rec-$rev
  rm -rf "${HOME:?}/.cache/$tgt" && mkdir -p "$HOME/.cache/$tgt"
  echo "# target cache $tgt: empty ($(find "$HOME/.cache/$tgt" -mindepth 1 | wc -l) entries)"
  c 0 "$rev-version" "$WORK/$rev" "$tgt" --version
  "$RUNNER" "$WORK/$rev" "$tgt" metadata --locked --no-deps --format-version 1 > "$OUT/$rev-metadata.json" 2> "$OUT/$rev-metadata.err"
  echo "# $rev cargo metadata --locked --no-deps: exit=$? packages=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["packages"]))' "$OUT/$rev-metadata.json") postfiat-state-engine=$(grep -c '"name":"postfiat-state-engine"' "$OUT/$rev-metadata.json")"
  c 0 "$rev-node" "$WORK/$rev" "$tgt" build --locked -p postfiat-node --bin postfiat-node
  x sha256sum "$HOME/.cache/$tgt/debug/postfiat-node"
done
check "state engine absent at base, present at head" bash -c \
  "! grep -q '\"name\":\"postfiat-state-engine\"' '$OUT/base-metadata.json' && grep -q '\"name\":\"postfiat-state-engine\"' '$OUT/head-metadata.json'"
rm -rf "${HOME:?}/.cache/pr554-rec-base"
echo "== 3. head: crate tests, fmt, clippy"
c 0 head-test "$WORK/head" pr554-rec-head test --locked -p postfiat-state-engine
x grep -E '^(     Running|test result:|test .* \.\.\. )' "$OUT/head-test.txt"
echo "# head test totals: $(awk '/^test result:/{p+=$4; f+=$6; i+=$8} END{print p" passed, "f" failed, "i" ignored"}' "$OUT/head-test.txt")"
check "head crate tests: 0 failed, 28 passed (20 durability + 3 unit + 3 vectors + 1 roots + 1 growth gate)" bash -c \
  "test \"\$(awk '/^test result:/{p+=\$4; f+=\$6} END{print p, f}' '$OUT/head-test.txt')\" = '28 0'"
for t in six_spec_recovery_cases published_three_height_checkpoint_bytes journal_vector_and_pinned_delete canonical_vectors_and_duplicate_rejection; do
  check "test $t ok" grep -q "^test $t \.\.\. ok$" "$OUT/head-test.txt"
done
c 0 head-fmt "$WORK/head" pr554-rec-head fmt --all -- --check
# rustfmt.toml sets nightly-only options; stable rustfmt warns about each one, so count only diffs
echo "# head fmt: $(grep -c "^Warning: can't set" "$OUT/head-fmt.txt") nightly-only-option warnings, $(grep -c '^Diff in' "$OUT/head-fmt.txt") diffs"
check "head cargo fmt --check reported no diff" bash -c "! grep -q '^Diff in' '$OUT/head-fmt.txt'"
c 0 head-clippy "$WORK/head" pr554-rec-head clippy --locked -p postfiat-state-engine --all-targets --all-features -- -D warnings
check "clippy: no warning or error lines" bash -c "! grep -qE '^(warning|error)' '$OUT/head-clippy.txt'"
echo "== 4. Part S section 6 vectors and recovery examples"
d spec-script -v "$WORK/spec:/spec:ro" -- python3 -I /spec/scripts/test-ledger-state-spec -v
check "spec reference script: test_storage_vectors ok" grep -q '^test_storage_vectors .* ok$' "$OUT/spec-script.txt"
x "$HERE/harness-cargo.sh" "$WORK/head" "$HERE/harness" pr554-rec-harness build --release --locked
HB=$HOME/.cache/pr554-rec-harness/release
x sha256sum "$HB/pr554-edge"
d vectors -v "$HB:/b:ro" -- /b/pr554-edge vectors /tmp/v
x python3 -I "$HERE/vectors-compare.py" "$WORK/spec/docs/specs/ledger-state-by-key-v1.md" "$OUT/vectors.txt"
d recovery -v "$HB:/b:ro" -- /b/pr554-edge recovery /tmp/r
check "recovery examples: 9/9 checks matched" grep -q '^RECOVERY matched 9/9 ' "$OUT/recovery.txt"
echo "== 5. edge cases (throwaway temp dirs, tmpfs /small 24 MiB, tmpfs /acks)"
EW=$WORK/edge && mkdir -p "$EW" && chmod 777 "$EW"
d edge --tmpfs /small:rw,size=24m,mode=1777 --tmpfs /acks:rw,size=16m,mode=1777 -v "$HB:/b:ro" -v "$HERE:/h:ro" -v "$EW:/work" -- \
  python3 -I /h/edge.py --bin /b/pr554-edge --work /work --small /small --acks /acks
check "edge.py: every case matched its expectation" grep -qE '^RESULT edge cases: ([0-9]+)/\1 matched' "$OUT/edge.txt"
RO=$(ls -d "$EW"/*-d2-rostore)
echo "CASE d2-readonly-mount: prepared store (height 6) bind-mounted read-only; files, open, write, files"
d d2-files-before -v "$HB:/b:ro" -v "$RO:/ro:ro" -- /b/pr554-edge files /ro/store
d d2-open -v "$HB:/b:ro" -v "$RO:/ro:ro" -- /b/pr554-edge inspect /ro/store
d d2-write -v "$HB:/b:ro" -v "$RO:/ro:ro" -- bash -c '/b/pr554-edge write /ro/store /tmp/ack 8; echo "write exit=$?"'
d d2-files-after -v "$HB:/b:ro" -v "$RO:/ro:ro" -- /b/pr554-edge files /ro/store
d d2-open-rw -v "$HB:/b:ro" -v "$RO:/rw" -- /b/pr554-edge inspect /rw/store
check "d2: read-only mount open refused (ReadOnlyFilesystem), write refused, files unchanged; read-write open healthy at 6" bash -c \
  "grep -q '^OPEN_ERR kind=ReadOnlyFilesystem' '$OUT/d2-open.txt' && grep -q '^OPEN_ERR' '$OUT/d2-write.txt' && grep -q '^write exit=2' '$OUT/d2-write.txt' \
   && [ \"\$(grep tree_sha256 '$OUT/d2-files-before.txt')\" = \"\$(grep tree_sha256 '$OUT/d2-files-after.txt')\" ] \
   && grep -q '^MODEL height=6 .* root_match=true .* row_value_mismatches=0' '$OUT/d2-open-rw.txt'"
echo "== 6. growth example, 1,000,000 entries (1M leg only; shared machine, not comparable with the PR's numbers)"
c 0 growth-build "$WORK/head" pr554-rec-head build --release --locked -p postfiat-state-engine --features work-counts --example growth
GW=$WORK/growth && mkdir -p "$GW" && chmod 777 "$GW"
printf '$ [container, --network none --cpus 2 --memory 4g] python3 -I growth.py (1M)\n'
docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$WORK/head:/src:ro" -v "$HOME/.cache/pr554-rec-head/release/examples:/bin2:ro" -v "$HERE:/h:ro" -v "$GW:/g" -w /tmp \
  "$IMG" python3 -I -u /h/growth.py --script /src/scripts/test-state-engine-growth --binary /bin2/growth --scratch /g --out /g/out 2>&1 | tee "$OUT/growth.txt"
rc=${PIPESTATUS[0]}; echo "# exit=$rc"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
check "growth: 1M mixed root series equals PUBLISHED_ROOT_SERIES (cold and warm)" \
  test "$(grep -c '^GROWTH \(cold\|warm\) mixed root series .* match=True$' "$OUT/growth.txt")" = 2
check "growth: cold blocks with overlapping old-value pages are the same blocks as in the PR's own 1M data" \
  test "$(grep -c '^GROWTH overlap cold .* same_blocks=True$' "$OUT/growth.txt")" = 3
check "growth: both deliberate scans rejected by the PR's gate" \
  test "$(grep -c '^GROWTH control .* rejected_by_gate=True' "$OUT/growth.txt")" = 2
x mkdir -p "$HERE/growth-1m"
x cp "$GW"/out/1000000-cold.csv "$GW"/out/1000000-warm.csv "$GW"/out/1000000-compaction.csv "$GW"/out/1000000-controls.csv "$HERE/growth-1m/"
x bash -c "head -c 2000 '$GW'/out/*.startup"
echo "== 7. live nodes after"
live after
echo "# leftover rust containers: $(docker ps -q --filter ancestor=$IMG | wc -l)"
cd / && rm -rf "$WORK" "${HOME:?}/.cache/pr554-rec-base" "${HOME:?}/.cache/pr554-rec-head" "${HOME:?}/.cache/pr554-rec-harness"
echo "# task_00b7 PR #554 review run end $(date -u +%FT%TZ) recorder_fails=$FAILS"
[ "$FAILS" = 0 ]
