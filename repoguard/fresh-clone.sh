#!/usr/bin/env bash
# fresh-clone.sh: anonymous fresh-clone verification of one published commit (for logs/repoguard/03-fresh-clone.log).
# Usage: [REPOGUARD_TOKEN=...] bash repoguard/fresh-clone.sh SHA [LABEL]   (LABEL default 03-fresh-clone)
# Clones the public repo over HTTPS with no credentials into a new temp dir (under REPOGUARD_CLONE_PARENT,
# default ~/.cache; not /tmp, which hardened hosts mount noexec), checks out SHA, prints sha256 of the key files,
# then runs `repoguard/record.sh LABEL --full` and `repoguard/compose-drill.sh` (when present) from the clone. The clone itself is anonymous; the live
# API checks in record.sh use REPOGUARD_TOKEN when set (never printed), as in 01/02. The temp dir is removed
# afterwards and its path is never printed.
set -uo pipefail
sha="${1:?usage: bash repoguard/fresh-clone.sh SHA [LABEL]}"
label="${2:-03-fresh-clone}"
url="https://github.com/darkmatter-sudo/postfiat-validator-installer.git"
parent="${REPOGUARD_CLONE_PARENT:-${XDG_CACHE_HOME:-$HOME/.cache}}"
mkdir -p "$parent" || exit 2
work="$(mktemp -d "$parent/repoguard-clone-XXXXXX")"
trap 'rm -rf "$work"' EXIT
cd "$work" || exit 2
echo "repoguard fresh clone - $(date -u +%FT%TZ) - $url @ $sha"
echo
echo "\$ GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q $url repo"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" repo || { echo "clone failed"; exit 1; }
cd repo || exit 2
echo "\$ git checkout -q $sha"
git checkout -q "$sha" || { echo "checkout failed"; exit 1; }
echo "HEAD $(git rev-parse HEAD) | $(git log -1 --format='%an <%ae> %cI %s')"
echo
echo "\$ sha256sum <key files>"
sha256sum repoguard/check_repoguard.py repoguard/fixtures/*.json repoguard/record.sh repoguard/tests/test_repoguard.py install.sh
echo
bash repoguard/record.sh "$label" --full
rc=$?
if [ -f repoguard/compose-drill.sh ]; then
  echo; echo "\$ bash repoguard/compose-drill.sh"
  bash repoguard/compose-drill.sh || rc=1
fi
echo
echo "FRESH CLONE $sha exit $rc"
exit "$rc"
