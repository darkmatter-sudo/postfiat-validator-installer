#!/usr/bin/env bash
# fresh-clone: anonymous public clone of this repo at a commit, then (task_b4d74059857f59a2315f213a36c1b398)
#   1. sha256 of the code files = the run copies recorded in the live runs (logs 04 AFTER and 03 fix)
#   2. the offline suite (shellcheck + ruff + pytest) from the clone
#   3. the recorded two-host check run FROM THE CLONE (drill/check-run.sh, read-only, NC=1: planted admin=0.0.0.0
#      negative control in a throwaway container). Must be: validator exit 0, sentry exit 0, control FLAGGED.
# Needs origin/main == SHA at clone time (check-run.sh refuses an unpushed or older HEAD).
#   bash rpcauthz/drill/fresh-clone.sh SHA 2>&1 | tee LOG
# The work dir is a new mktemp dir under ~/.cache, mode 755 (/tmp is noexec here), removed at the end.
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#$(hostname)#<host>#g"; }
x() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { x "$@" || FAILS=$((FAILS + 1)); }
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | rpcauthz fresh-clone verification at $SHA | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755; /tmp is noexec on this host)"
cd "$W" || exit 3
must "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo"
cd repo || exit 3
must "git checkout -q $SHA && git rev-parse HEAD && git rev-parse origin/main"
must "test \"\$(git rev-parse origin/main)\" = $SHA && echo 'origin/main == pin'"
must "git status --short | wc -l"
echo "== 1. code files vs the run copies recorded in the live runs (04 AFTER: checker; 03 fix: fix-sentry-network.sh)"
must "sha256sum rpcauthz/pft-rpcauthz.sh rpcauthz/pft_rpcauthz.py rpcauthz/policy/expected.yaml rpcauthz/fix-sentry-network.sh"
for f in rpcauthz/pft-rpcauthz.sh:04-after rpcauthz/pft_rpcauthz.py:04-after rpcauthz/policy/expected.yaml:04-after rpcauthz/fix-sentry-network.sh:03-fix; do
  must "h=\$(sha256sum ${f%%:*} | cut -c1-64); grep -c \"^  \$h\$\" rpcauthz/logs/task_b4d7-${f#*:}.log && echo '${f%%:*}: hash recorded twice (local + sentry run copy) in log ${f#*:}'"
done
echo "== 2. offline suite"
must "TMPDIR=$W bash rpcauthz/tests/run-tests.sh </dev/null 2>&1 | tail -n 3"
must "shellcheck rpcauthz/drill/fresh-clone.sh && echo 'shellcheck fresh-clone.sh: OK'"
echo "== 3. two-host check run from the clone (read-only) + negative control"
must "RUN=fc LABEL=fresh-clone NC=1 bash rpcauthz/drill/check-run.sh 2>&1"
echo; echo "fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> fails=$FAILS"
[ "$FAILS" = 0 ]
