#!/usr/bin/env bash
# Recorded fresh public clone of the PR branch for postfiatl1v2 #340:
# HEAD check, two-file diff, then OFFLINE (unshare -rn, no network) RED on
# base + new tests only, GREEN at the PR head, the fixture-driven report test,
# py_compile, ruff (pyflakes rules) and the issue reproduction on both trees.
# Usage: fresh-clone.sh <expected-pr-head-sha>
set -uo pipefail
EXPECT=$1
BASE=f6fd31608933bd58c95a4b2d659e0c48d71531ca
SCRIPT=scripts/testnet-monitor-snapshot
TESTS=python/tests/test_monitor_snapshot.py
UNIT=(python3 -m unittest discover -v -s python/tests -p test_monitor_snapshot.py)
FIXTURE=test_endpoint_monitor_reads_metrics_from_their_actual_sections
PYTEST=(python3 -m pytest -p no:cacheprovider -q -rA)
WORK=$(mktemp -d /tmp/l1v2-mempool.XXXXXX)
cp "$(dirname "$0")/repro.py" "$WORK/repro.py" || exit 2
REPRO=../repro.py
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
off() { printf '$ [offline]'; printf ' %q' "$@"; printf '\n'; unshare -rn -- "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
echo "# l1v2-mempool-unavailable fresh public clone $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
x git clone -q --branch mempool-pending-unavailable https://github.com/darkmatter-sudo/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git remote add upstream https://github.com/postfiatorg/postfiatl1v2.git
x git fetch -q upstream main
HEAD_SHA=$(git rev-parse HEAD)
echo "# HEAD=$HEAD_SHA expected=$EXPECT match=$([ "$HEAD_SHA" = "$EXPECT" ] && echo yes || echo NO)"
x git merge-base --is-ancestor "$BASE" HEAD
x git log --format='%H parent=%P %s' "$BASE..HEAD"
x git diff --stat "$BASE..HEAD"
x git diff --numstat "$BASE..HEAD"
x git diff --name-only "$BASE..HEAD"
echo "# --- network is off for everything below"
off python3 -c 'import socket; socket.create_connection(("github.com", 443), 3)'
x python3 --version
x python3 -m pytest --version
echo "# --- RED tree: base $BASE with only the new test file from HEAD"
x git worktree add -q --detach ../red "$BASE"
x git -C ../red checkout "$HEAD_SHA" -- "$TESTS"
x git -C ../red rev-parse HEAD
x git -C ../red status --porcelain
x git -C ../red diff --stat "$BASE"
echo "# script blob in RED tree $(git -C ../red hash-object "$SCRIPT") == base $(git rev-parse "$BASE:$SCRIPT")"
echo "# test blob in RED tree $(git -C ../red hash-object "$TESTS") == head $(git rev-parse "HEAD:$TESTS")"
(cd ../red && off "${UNIT[@]}") 2>&1
(cd ../red && off "${UNIT[@]}" -k "$FIXTURE") 2>&1
(cd ../red && off python3 -I "$REPRO" "$SCRIPT") 2>&1
echo "# --- GREEN: PR head"
off "${UNIT[@]}" 2>&1
off "${UNIT[@]}" -k "$FIXTURE" 2>&1
echo "# CI runner (product-security-ci.yml runs pytest python/tests)"
off "${PYTEST[@]}" "$TESTS" 2>&1
off python3 -I "$REPRO" "$SCRIPT" 2>&1
echo "# --- compile and lint (PR head)"
off python3 -I -m py_compile "$SCRIPT" "$TESTS"
x ruff --version
off ruff check --isolated --no-cache --select E4,E7,E9,F "$SCRIPT" "$TESTS"
echo "# pyflakes is not installed on this host (next line); ruff F rules above are the pyflakes checks"
off python3 -I -m pyflakes --version
echo "# HEAD after runs $(git rev-parse HEAD) tree clean: $([ -z "$(git status --porcelain)" ] && echo yes || echo NO)"
echo "# done $(date -u +%FT%TZ)"
cd / && rm -rf "$WORK"
