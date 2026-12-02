#!/usr/bin/env bash
# fresh-clone.sh: anonymous public clone of this repo at a commit, then (task_fa00cbe360bc54137178afd1d439856f) the
# sha256 of every resolvers/ script, shellcheck, the stubbed suite (tests/run-tests.sh) and the offline netplan merge
# proof (tests/netplan-merge.sh), all run from the clone. No root, no host config change, no network after the clone.
#   bash resolvers/drill/fresh-clone.sh SHA 2>&1 | tee LOG
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g"; }
x() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { x "$@" || FAILS=$((FAILS + 1)); }
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | resolvers fresh-clone verification at $SHA | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(netplan --help >/dev/null 2>&1 && echo netplan present)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755)"
cd "$W" || exit 3
must "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo"
cd repo || exit 3
must "git checkout -q $SHA && git rev-parse HEAD"
must "[ \"\$(git rev-parse HEAD)\" = $SHA ]"
must "git status --short | wc -l"
F="resolvers/pft-resolvers.sh resolvers/tests/run-tests.sh resolvers/tests/netplan-merge.sh resolvers/drill/run.sh resolvers/drill/red.pl resolvers/drill/fresh-clone.sh"
must "sha256sum $F"
must "shellcheck $(echo "$F" | tr ' ' '\n' | grep '\.sh$' | tr '\n' ' ') && echo 'shellcheck: clean'"
must "TEST_TMPDIR=$W bash resolvers/tests/run-tests.sh > $W/tests.out 2>&1; rc=\$?; cat $W/tests.out; exit \$rc"
must "grep -c '^ok ' $W/tests.out; ! grep -q '^FAIL ' $W/tests.out"
must "TEST_TMPDIR=$W bash resolvers/tests/netplan-merge.sh"
echo "RESULT: $([ "$FAILS" = 0 ] && echo "PASS - 0 failed" || echo "FAIL - $FAILS failed")"
[ "$FAILS" = 0 ]
