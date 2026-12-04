#!/usr/bin/env bash
# fresh-clone.sh: anonymous fresh-clone reproduction of one published commit (logs/uninstfix/06-fresh-clone.log).
# Usage: bash uninstfix/fresh-clone.sh SHA
# Clones the public repo over HTTPS with no credentials into a new temp dir (under UNINSTFIX_CLONE_PARENT, default
# ~/.cache; not /tmp, which hardened hosts mount noexec), checks out SHA, prints sha256 of the changed files, then
# runs `uninstfix/run-harness.sh <clone> green` from the clone. The temp dir is removed afterwards; its path is
# never printed (the harness prints commit SHAs only).
set -uo pipefail
sha="${1:?usage: bash uninstfix/fresh-clone.sh SHA}"
url="https://github.com/darkmatter-sudo/postfiat-validator-installer.git"
parent="${UNINSTFIX_CLONE_PARENT:-${XDG_CACHE_HOME:-$HOME/.cache}}"
mkdir -p "$parent" || exit 2
work="$(mktemp -d "$parent/uninstfix-clone-XXXXXX")"
trap 'rm -rf "$work"' EXIT
cd "$work" || exit 2
echo "uninstfix fresh clone - $(date -u +%FT%TZ) - $url @ $sha"
echo
echo "\$ GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q $url repo"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" repo || { echo "clone failed"; exit 1; }
cd repo || exit 2
echo "\$ git checkout -q $sha"
git checkout -q "$sha" || { echo "checkout failed"; exit 1; }
echo "HEAD $(git rev-parse HEAD) | $(git log -1 --format='%an %cI %s')"
echo
echo "\$ sha256sum <changed files>"
sha256sum vulnscan/install.sh patch/install.sh upstreamwatch/pft-upstreamwatch.sh \
  upstreamwatch/tests/test_upstreamwatch.py uninstfix/cases.sh uninstfix/run-harness.sh uninstfix/stub-systemctl \
  uninstfix/Dockerfile uninstfix/tests/test_heal_unit_missing.py
echo
echo "\$ bash uninstfix/run-harness.sh . green"
bash uninstfix/run-harness.sh . green
rc=$?
echo
echo "FRESH CLONE $sha exit $rc"
exit "$rc"
