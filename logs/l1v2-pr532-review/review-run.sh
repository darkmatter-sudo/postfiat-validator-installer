#!/usr/bin/env bash
# Recorded Linux end-to-end review of postfiatorg/postfiatl1v2 PR #532 (base vs head).
#   1. anonymous clone of upstream, PR head + base checked against the pinned SHAs
#   2. per revision, in a throwaway rust:1.95.0-bookworm container (l1v2-cargo.sh:
#      --rm, --cpus 2, --memory 4g, debuginfo 0): toolchain, build postfiat-node,
#      sha256 of the binary, validator_top lib tests
#   3. devnet_review.py in a throwaway container with --network none: single-validator
#      devnet (test keys only), top --once json/text per revision, ground truth,
#      edge cases, schema table check
#   4. live-node guard: the live validator/sentry containers are only read
#      (docker inspect StartedAt/RestartCount, pft-integrity verify) before and after
# Each revision gets its own target cache (both trees mount at /src), seeded from a
# copy of an earlier main build's debug/ dir; postfiat-node itself is recompiled.
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
HEAD_SHA=fc55b10be68ae313087f243c9e8b371faff82422
BASE_SHA=d7a1fac51cbf4c084b4fa3c09d1e4932c7b06cc5
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=$HERE/l1v2-cargo.sh
SEED=$HOME/.cache/l1v2-target/debug
WORK=$(mktemp -d "$HOME/.cache/pr532rec.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
# c <dir> <target-cache> <cargo args...>: cargo in the throwaway container; third-party "Compiling" lines dropped
c() { local d=$1 t=$2; shift 2; printf '$ [container %s, target %s] cargo' "${d##*/}" "$t"; printf ' %q' "$@"; printf '\n'
  "$RUNNER" "$d" "$t" "$@" 2>&1 | grep -vP '^ +Compiling (?!postfiat)'; rc=${PIPESTATUS[0]}; echo "# exit=$rc"
  [ "$rc" = 0 ] || FAILS=$((FAILS + 1)); return "$rc"; }
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
echo "# task_755f PR #532 review run start $(date -u +%FT%TZ)"
echo "# recorder sha256 $(sha256sum "$0" | cut -c1-64) review-run.sh"
echo "# harness  sha256 $(sha256sum "$HERE/devnet_review.py" | cut -c1-64) devnet_review.py"
echo "# wrapper  sha256 $(sha256sum "$RUNNER" | cut -c1-64) l1v2-cargo.sh"
live before
echo "== 1. anonymous upstream clone"
cd "$WORK" || exit 2
x git clone -q https://github.com/postfiatorg/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git fetch -q origin pull/532/head:pr532
echo "# pr532 head=$(git rev-parse pr532) expected=$HEAD_SHA match=$([ "$(git rev-parse pr532)" = "$HEAD_SHA" ] && echo yes || echo NO)"
echo "# merge-base(main, pr532)=$(git merge-base origin/main pr532) expected base=$BASE_SHA match=$([ "$(git merge-base origin/main pr532)" = "$BASE_SHA" ] && echo yes || echo NO)"
x git log --format='%H parent=%P %s' "$BASE_SHA..$HEAD_SHA"
x git diff --name-status "$BASE_SHA" "$HEAD_SHA"
x git diff --numstat "$BASE_SHA" "$HEAD_SHA"
x git worktree add -q --detach "$WORK/base" "$BASE_SHA"
x git worktree add -q --detach "$WORK/head" "$HEAD_SHA"
mkdir -p "$WORK/bin" "$WORK/devnet/cwd"
for rev in base head; do
  echo "== 2. $rev: build + validator_top tests ($(git -C "$WORK/$rev" rev-parse HEAD))"
  tgt=pr532-rec-$rev
  rm -rf "${HOME:?}/.cache/$tgt" && mkdir -p "$HOME/.cache/$tgt" && cp -a "$SEED" "$HOME/.cache/$tgt/"
  echo "# target cache $tgt seeded from a copy of an earlier main build (dependencies only matter; postfiat-node is rebuilt below)"
  c "$WORK/$rev" "$tgt" --version
  c "$WORK/$rev" "$tgt" build --locked -p postfiat-node --bin postfiat-node
  x install -m 755 "$HOME/.cache/$tgt/debug/postfiat-node" "$WORK/bin/postfiat-node-$rev"
  x sha256sum "$WORK/bin/postfiat-node-$rev"
  c "$WORK/$rev" "$tgt" test --locked -p postfiat-node --lib validator_top
done
echo "== 3. throwaway devnet review (container pr532-devnet, --network none)"
x docker run --rm --name pr532-devnet --network none --memory 1g --cpus 1 --tmpfs /tmp:mode=1777 \
  --user "$(id -u):$(id -g)" -e HOME=/w/cwd -w /w/cwd \
  -v "$WORK/bin:/bin2:ro" -v "$HERE:/tools:ro" -v "$WORK/head/docs/specs:/spec:ro" -v "$WORK/devnet:/w" \
  rust:1.95.0-bookworm python3 -u /tools/devnet_review.py \
  /bin2/postfiat-node-base /bin2/postfiat-node-head /spec/validator-rpc-profiles-v1.md /w
echo "# leftover pr532 containers: $(docker ps -aq --filter name=pr532 | wc -l)"
echo "== 4. live nodes after"
live after
cd / && rm -rf "$WORK" "${HOME:?}/.cache/pr532-rec-base" "${HOME:?}/.cache/pr532-rec-head"
echo "# task_755f PR #532 review run end $(date -u +%FT%TZ) recorder_fails=$FAILS"
[ "$FAILS" = 0 ]
