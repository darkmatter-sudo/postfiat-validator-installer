#!/usr/bin/env bash
# Recorded fresh public clone of the PR branch for postfiatl1v2 #305:
# HEAD check, three-file diff, OFFLINE (unshare -rn) RED on base + the new test
# only, GREEN at the PR head (unittest + pytest), an unparseable-constant control,
# py_compile and ruff (pyflakes rules); then a throwaway-container build of
# postfiat-node + postfiat-storage-verify from the clone and the live repro
# (repro-305.sh, --network none) of the issue and of the verbatim runbook block
# from the base and the head runbook.
# Usage: fresh-clone.sh <expected-pr-head-sha>
set -uo pipefail
EXPECT=$1
BASE=f6fd31608933bd58c95a4b2d659e0c48d71531ca
TEST=scripts/test_account_tx_doc_schemas.py
RUST=crates/node/src/account_tx_disk_index.rs
RUNBOOK=docs/runbooks/account-tx-index.md
UNIT=(python3 -m unittest -v "$TEST")
PYTEST=(python3 -m pytest -p no:cacheprovider -q -rA "$TEST")
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=$HERE/l1v2-cargo.sh
IMAGE=pft-l1v2-repro:305
WORK=$(mktemp -d /tmp/l1v2-305.XXXXXX)
TARGET_CACHE=l1v2-target
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
off() { printf '$ [offline]'; printf ' %q' "$@"; printf '\n'; unshare -rn -- "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
cargo_c() { printf '$ cargo'; printf ' %q' "$@"; printf '   # rust:1.95.0-bookworm --rm --cpus 2 --memory 4g, debuginfo 0, warm dependency cache\n'; "$RUNNER" . "$TARGET_CACHE" "$@" 2>&1 | grep -E 'Compiling postfiat-(node|storage) |Finished|error'; rc=${PIPESTATUS[0]}; echo "# exit=$rc"; return "$rc"; }
echo "# l1v2-account-tx-schema fresh public clone $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
x git clone -q --branch account-tx-doc-schema-v6 https://github.com/darkmatter-sudo/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git remote add upstream https://github.com/postfiatorg/postfiatl1v2.git
x git fetch -q upstream main
HEAD_SHA=$(git rev-parse HEAD)
echo "# HEAD=$HEAD_SHA expected=$EXPECT match=$([ "$HEAD_SHA" = "$EXPECT" ] && echo yes || echo NO)"
x git merge-base --is-ancestor "$BASE" HEAD
x git log --format='%H parent=%P %ad %s' --date=iso "$BASE..HEAD"
x git diff --name-status "$BASE..HEAD"
x git diff --stat "$BASE..HEAD"
echo "# v6 constants at HEAD (unchanged from base: $(git diff --quiet "$BASE..HEAD" -- "$RUST" && echo yes || echo NO))"
x grep -n '^const ACCOUNT_TX_.*_SCHEMA' "$RUST"
x grep -n 'postfiat-account-tx-[a-z-]*-v[0-9]' "$RUNBOOK" docs/rpc/account-history.md
echo "# --- network is off for the Python checks below (next check must fail: no network)"
off python3 -c 'import socket; socket.create_connection(("github.com", 443), 3)'
x python3 --version
x python3 -m pytest --version
echo "# --- RED tree: base $BASE with only the new test file from HEAD"
x git worktree add -q --detach ../red "$BASE"
x git -C ../red checkout "$HEAD_SHA" -- "$TEST"
x git -C ../red status --porcelain
x git -C ../red diff --cached --name-status "$BASE"
echo "# docs blobs in RED tree == base: $(git -C ../red hash-object "$RUNBOOK") $(git rev-parse "$BASE:$RUNBOOK")"
(cd ../red && off "${UNIT[@]}") 2>&1
(cd ../red && off "${PYTEST[@]}") 2>&1 | tail -8
echo "# --- GREEN: PR head"
off "${UNIT[@]}" 2>&1
off "${PYTEST[@]}" 2>&1 | tail -3
echo "# --- control: an unparseable Rust constant must fail the test (scratch copy of HEAD)"
x git worktree add -q --detach ../ctl "$HEAD_SHA"
x sed -i 's/"postfiat-account-tx-disk-index-v6"/"postfiat-account-tx-disk-index-vX"/' "../ctl/$RUST"
x git -C ../ctl diff --stat
(cd ../ctl && off "${UNIT[@]}") > ../ctl.out 2>&1
grep -E '^(\$|ERROR|ValueError|Ran|OK|FAILED|# exit=)' ../ctl.out
echo "# --- compile and lint (PR head)"
off python3 -I -m py_compile "$TEST"
x ruff --version
off ruff check --isolated --no-cache --select E4,E7,E9,F "$TEST"
off ruff format --isolated --check "$TEST"
echo "# --- throwaway container build from this clone (target cache $TARGET_CACHE)"
x docker image inspect --format '{{.Id}}' rust:1.95.0-bookworm "$IMAGE"
cargo_c build --locked -p postfiat-node -p postfiat-storage --bin postfiat-node --bin postfiat-storage-verify
BIN=$HOME/.cache/$TARGET_CACHE/debug
x git show "$BASE:$RUNBOOK" > ../base-runbook.md
echo "# --- live repro in $IMAGE (--network none, read-only mounts, uid $(id -u))"
printf '$ docker run --rm --network none ... %s bash /r/repro-305.sh /bin-l1v2/postfiat-node /bin-l1v2/postfiat-storage-verify /md/head.md /md/base.md\n' "$IMAGE"
docker run --rm --network none --user "$(id -u):$(id -g)" \
  -v "$BIN:/bin-l1v2:ro" -v "$HERE:/r:ro" \
  -v "$PWD/$RUNBOOK:/md/head.md:ro" -v "$WORK/base-runbook.md:/md/base.md:ro" \
  "$IMAGE" bash /r/repro-305.sh /bin-l1v2/postfiat-node /bin-l1v2/postfiat-storage-verify /md/head.md /md/base.md 2>&1
echo "# docker run exit=$?"
echo "# head runbook in container == clone: $(sha256sum < "$RUNBOOK" | cut -d' ' -f1)"
echo "# HEAD after runs $(git rev-parse HEAD) tree clean: $([ -z "$(git status --porcelain)" ] && echo yes || echo NO)"
echo "# done $(date -u +%FT%TZ)"
cd / && rm -rf "$WORK"
