#!/usr/bin/env bash
# fresh-clone.sh: anonymous fresh-clone verification of one published commit (for logs/alertcov/03-fresh-clone.log).
# Usage: bash alertcov/fresh-clone.sh SHA
# Clones the public repo over HTTPS with no credentials into a new temp dir (under ALERTCOV_CLONE_PARENT, default
# ~/.cache), checks out SHA, prints sha256 of the key files, then runs `alertcov/record.sh 03-fresh-clone --full` from the clone (checker, promtool tests for every
# tests file, amtool check-config, pytest, ruff, shellcheck, pft-pubscan). The temp dir is removed afterwards.
set -uo pipefail
sha="${1:?usage: bash alertcov/fresh-clone.sh SHA}"
url="https://github.com/darkmatter-sudo/postfiat-validator-installer.git"
# not /tmp: hardened hosts mount /tmp and /var/tmp noexec (../mounts), which breaks executable wrappers such as
# pubscan/pft-pubscan inside the clone. The clone path is never printed.
parent="${ALERTCOV_CLONE_PARENT:-${XDG_CACHE_HOME:-$HOME/.cache}}"
mkdir -p "$parent" || exit 2
work="$(mktemp -d "$parent/alertcov-clone-XXXXXX")"
trap 'rm -rf "$work"' EXIT
cd "$work" || exit 2
echo "alertcov fresh clone - $(date -u +%FT%TZ) - $url @ $sha"
echo
echo "\$ GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q $url repo"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" repo || { echo "clone failed"; exit 1; }
cd repo || exit 2
echo "\$ git checkout -q $sha"
git checkout -q "$sha" || { echo "checkout failed"; exit 1; }
echo "HEAD $(git rev-parse HEAD) | $(git log -1 --format='%an <%ae> %s')"
echo
echo "\$ sha256sum <key files>"
sha256sum alertcov/check_alertcov.py alertcov/intent.tsv alertcov/allow.tsv alertcov/record.sh \
  alertcov/tests/test_alertcov.py alerts/alertmanager.yml alerts/gen_tests.py alerts/tests.yml
echo
echo "\$ python3 alerts/gen_tests.py | cmp - alerts/tests.yml   # generated tests file is up to date"
python3 alerts/gen_tests.py | cmp - alerts/tests.yml && echo "identical"
gen=$?
echo
bash alertcov/record.sh 03-fresh-clone --full
rc=$?
[ "$gen" -eq 0 ] || rc=1
echo
echo "FRESH CLONE $sha exit $rc"
exit "$rc"
