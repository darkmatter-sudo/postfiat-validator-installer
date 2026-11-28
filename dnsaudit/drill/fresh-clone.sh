#!/usr/bin/env bash
# fresh-clone.sh: anonymous public clone of this repo at a commit, then (task_fdeb1b1d3a29511fc05c433026b34d6a)
# the sha256 of the three installed dnsaudit files against what logs/02-install.log recorded on both hosts, and the
# full recorded test set (tests/record-tests.sh: shellcheck, ruff, offline suite, promtool, rule + script mutants)
# run from the clone. No host config and no network after the clone; promtool uses the pinned local image.
#   bash dnsaudit/drill/fresh-clone.sh SHA 2>&1 | tee LOG
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g"; }
x() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { x "$@" || FAILS=$((FAILS + 1)); }
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | dnsaudit fresh-clone verification at $SHA | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755)"
cd "$W" || exit 3
must "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo"
cd repo || exit 3
must "git checkout -q $SHA && git rev-parse HEAD"
must "git status --short | wc -l"
L=dnsaudit/logs/02-install.log
K="dnsaudit/pft-dnsaudit.sh dnsaudit/systemd/pft-dnsaudit.service dnsaudit/systemd/pft-dnsaudit.timer"
echo "== key files vs the files installed on both hosts (logs/02: validator lines 1-3, sentry lines 4-6)"
must "sha256sum $K > $W/now.full && cat $W/now.full && cut -c1-64 $W/now.full > $W/now.txt"
must "sed -n '/^\\\$ sha256sum \\/usr\\/local\\/bin\\/pft-dnsaudit /,/^  (exit/p' $L | grep -oE '^  [0-9a-f]{64}  /' | cut -c3-66 > $W/log.txt && cat $W/log.txt && wc -l < $W/log.txt"
n=0
for h in validator sentry; do
  n=$((n + 1))
  must "sed -n '$(((n - 1) * 3 + 1)),$((n * 3))p' $W/log.txt > $W/$h.txt && [ -s $W/$h.txt ] && diff $W/$h.txt $W/now.txt && echo 'identical: 3/3 sha256 equal $h (logs/02)'"
done
echo "== full recorded test set from the clone"
must "TEST_TMPDIR=$W bash dnsaudit/tests/record-tests.sh"
echo; echo "fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
