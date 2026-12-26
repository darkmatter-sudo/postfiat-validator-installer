#!/usr/bin/env bash
# fresh-clone.sh: anonymous fresh-clone verification of one published commit (for logs/uninstcheck/03-fresh-clone.log).
# Usage: bash uninstcheck/fresh-clone.sh SHA [LABEL]   (LABEL default 03-fresh-clone)
# Clones the public repo over HTTPS with no credentials into a new temp dir (under UNINSTCHECK_CLONE_PARENT,
# default ~/.cache; not /tmp, which hardened hosts mount noexec), checks out SHA, prints sha256 of the key files,
# then runs `uninstcheck/record.sh LABEL --full` and (when present) `uninstcheck/ci-redgreen.sh` from the clone; the
# last line ends `fails=N` (failed steps). The temp dir is removed afterwards and its path
# is never printed.
set -uo pipefail
sha="${1:?usage: bash uninstcheck/fresh-clone.sh SHA [LABEL]}"
label="${2:-03-fresh-clone}"
url="https://github.com/darkmatter-sudo/postfiat-validator-installer.git"
parent="${UNINSTCHECK_CLONE_PARENT:-${XDG_CACHE_HOME:-$HOME/.cache}}"
mkdir -p "$parent" || exit 2
work="$(mktemp -d "$parent/uninstcheck-clone-XXXXXX")"
trap 'rm -rf "$work"' EXIT
cd "$work" || exit 2
echo "uninstcheck fresh clone - $(date -u +%FT%TZ) - $url @ $sha"
echo
echo "\$ GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q $url repo"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" repo || { echo "clone failed"; exit 1; }
cd repo || exit 2
echo "\$ git checkout -q $sha"
git checkout -q "$sha" || { echo "checkout failed"; exit 1; }
echo "HEAD $(git rev-parse HEAD) | $(git log -1 --format='%an <%ae> %cI %s')"
echo
echo "\$ sha256sum <key files>"
sha256sum uninstcheck/check_uninst.py uninstcheck/reasons.tsv uninstcheck/installers.tsv uninstcheck/record.sh \
  uninstcheck/tests/test_uninst.py uninstcheck/ci-redgreen.sh uninstcheck/live/rollbackgc-cycle.sh rollbackgc/install.sh \
  ci/run-local.sh .github/workflows/ci.yml
echo
fails=0
bash uninstcheck/record.sh "$label" --full
rc=$?
[ "$rc" = 0 ] || fails=$((fails + 1))
if [ -f uninstcheck/ci-redgreen.sh ]; then
  echo
  echo "\$ bash uninstcheck/ci-redgreen.sh"
  bash uninstcheck/ci-redgreen.sh
  rg=$?
  [ "$rg" = 0 ] || fails=$((fails + 1))
  echo "(ci-redgreen exit $rg)"
fi
echo
echo "FRESH CLONE $sha record exit $rc fails=$fails"
exit "$((fails > 0))"
