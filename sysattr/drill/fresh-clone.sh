#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2088  # remote commands and ~ are quoted on purpose (they expand on the sentry)
# fresh-clone: anonymous public clone of this repo at a commit, then (task_ac677e84cb289cec51250612db092a92)
#   1. sha256 of pft-sysattr.sh + sysattr.py at the pin = the hashes in the header of every recorded window
#      (BEFORE and AFTER logs given as arguments)
#   2. the offline suite from the clone: shellcheck, ruff, 12 fixture tests, 7 mutants, 15 fix stub tests
#   3. live, read-only: the fix from the clone reports OK on the sentry, both nodes full, integrity PASS both
# Changes nothing on either host (check/verify/query only; the fix is copied to a scratch dir on the sentry and
# removed again).
#   bash sysattr/drill/fresh-clone.sh SHA WINDOW_LOG... 2>&1 | tee LOG
# REPO_URL overrides the clone source (dry runs against a local commit). The work dir is a new mktemp dir under
# ~/.cache, mode 755 (/tmp is noexec here), removed at the end.
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA WINDOW_LOG...}"; shift
REPO_URL="${REPO_URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"
D="~/pft-sysattr-fc-$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RI() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
trap 'rm -rf "$W"; R "rm -rf $D"' EXIT
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$(hostname)}"
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#$(hostname)#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
xs() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { "$@" || FAILS=$((FAILS + 1)); }
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | sysattr fresh-clone verification at $SHA | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2)"
echo "(work dir: a new mktemp dir under ~/.cache, mode 755; /tmp is noexec on this host)"
cd "$W" || exit 3
must xs "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q '$REPO_URL' repo"
cd repo || exit 3
must xs "git checkout -q $SHA && git rev-parse HEAD && git rev-parse origin/main"
must xs "git merge-base --is-ancestor $SHA origin/main && echo 'pin is on origin/main'"
must xs "test \"\$(git status --short | wc -l)\" = 0 && echo 'clean tree'"

echo; echo "== 1. analyzer at the pin = the copies hashed in each recorded window header"
must xs "sha256sum sysattr/pft-sysattr.sh sysattr/sysattr.py sysattr/fix/pft-sentry-upstream.sh"
for f in sysattr/pft-sysattr.sh sysattr/sysattr.py; do
  h="$(sha256sum "$f" | cut -c1-64)"; b="$(basename "$f")"
  for l in "$@"; do
    must xs "grep -nE '^# sha256 $h  $b\$' '$l' | sed 's#^#$(basename "$l"):#'"
  done
done

echo; echo "== 2. offline suite from the clone"
must xs "shellcheck sysattr/pft-sysattr.sh sysattr/tests/*.sh sysattr/drill/*.sh sysattr/fix/*.sh && echo 'shellcheck: OK'"
must xs "ruff check sysattr/sysattr.py sysattr/tests/test_sysattr.py && ruff format --check sysattr/sysattr.py sysattr/tests/test_sysattr.py"
must xs "TMPDIR=$W python3 -I -B sysattr/tests/test_sysattr.py </dev/null 2>&1 | tail -n 14"
must xs "TMPDIR=$W bash sysattr/tests/mutate.sh </dev/null 2>&1 | tail -n 10"
must xs "TMPDIR=$W bash sysattr/tests/test-sentry-upstream.sh </dev/null 2>&1 | tail -n 18"

echo; echo "== 3. live, read-only"
must xs "git archive $SHA sysattr/fix | RI 'mkdir -m 700 $D && tar -x -C $D' && R 'sudo -n bash $D/sysattr/fix/pft-sentry-upstream.sh check'"
must xs "R 'sudo -n docker exec postfiatd-sentry curl -s --max-time 10 http://localhost:5005/ -X POST -H \"Content-Type: application/json\" -d \"{\\\"method\\\":\\\"server_info\\\",\\\"params\\\":[{}]}\"' | jq -r '.result.info | \"sentry server_state=\\(.server_state) peers=\\(.peers)\"' | tee $W/s; grep -q 'server_state=full' $W/s"
must xs "curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005 | jq -r '.result.info | \"validator server_state=\\(.server_state) peers=\\(.peers)\"' | tee $W/v; grep -q 'server_state=full' $W/v"
must xs "{ sudo -n pft-integrity verify | tail -n 1; R 'sudo -n pft-integrity verify | tail -n 1'; } | tee $W/i; [ \"\$(grep -c 'RESULT: PASS' $W/i)\" = 2 ]"

echo; echo "fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> fails=$FAILS"
[ "$FAILS" = 0 ]
