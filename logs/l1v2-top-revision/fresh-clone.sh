#!/usr/bin/env bash
# Recorded fresh public clone of the PR branch: HEAD check, one-file diff stat,
# fmt, red (fix line reverted, tests kept), green, clippy. Cargo runs in the
# throwaway rust:1.95.0-bookworm container via l1v2-cargo.sh.
# Usage: task_87ed-fresh-clone.sh <expected-head-sha>
set -uo pipefail
EXPECT=$1
BASE=f6fd31608933bd58c95a4b2d659e0c48d71531ca
RUNNER="$HOME/work/scripts/l1v2-cargo.sh"
WORK=$(mktemp -d "$HOME/work/scratch/l1v2-fresh.XXXXXX")
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
cargo_c() { printf '$ cargo'; printf ' %q' "$@"; printf '   # rust:1.95.0-bookworm --rm --cpus 2 --memory 4g, debuginfo 0\n'; "$RUNNER" . l1v2-target "$@" 2>&1; rc=$?; echo "# exit=$rc"; return "$rc"; }
echo "# task_87ed fresh public clone $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
x git clone -q --branch top-revision-matches https://github.com/darkmatter-sudo/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git remote add upstream https://github.com/postfiatorg/postfiatl1v2.git
x git fetch -q upstream main
HEAD_SHA=$(git rev-parse HEAD)
echo "# HEAD=$HEAD_SHA expected=$EXPECT match=$([ "$HEAD_SHA" = "$EXPECT" ] && echo yes || echo NO)"
x git merge-base --is-ancestor "$BASE" HEAD
x git log --format='%H parent=%P %s' "$BASE..HEAD"
x git diff --stat "$BASE..HEAD"
x git diff --name-only "$BASE..HEAD"
cargo_c --version
cargo_c fmt --all -- --check
echo "# --- RED: fix line reverted to the main comparison, tests kept"
LINE=$(grep -n 'if revision_matches(installed_git_rev, &verified.git_revision) {' crates/node/src/validator_top.rs | cut -d: -f1)
echo "# fix line $LINE"
sed -i "${LINE}s/if revision_matches(installed_git_rev, &verified.git_revision) {/if installed_git_rev.is_some_and(|rev| rev == verified.git_revision) {/" crates/node/src/validator_top.rs
x git diff -U0 -- crates/node/src/validator_top.rs
cargo_c test -p postfiat-node --lib --locked validator_top
x git checkout -- crates/node/src/validator_top.rs
x git status --porcelain
echo "# --- GREEN: PR head"
cargo_c test -p postfiat-node --lib --locked validator_top
cargo_c clippy -p postfiat-node --all-targets --locked -- -D warnings
echo "# HEAD after runs $(git rev-parse HEAD) tree clean: $([ -z "$(git status --porcelain)" ] && echo yes || echo NO)"
echo "# done $(date -u +%FT%TZ)"
cd / && rm -rf "$WORK"
