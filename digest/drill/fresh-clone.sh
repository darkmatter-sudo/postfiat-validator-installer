#!/usr/bin/env bash
# fresh-clone: anonymous public clone of this repo at a commit, then the digest acknowledgement checks from the
# clone (task_635e step 5):
#   1. pin on origin/main, clean tree, sha256 of the changed files, digest/logs/SHA256SUMS verifies
#   2. ruff + shellcheck; unit tests (47); promtool check/test of alerts/digest.rules.yml; RED: the ack tests against
#      pft_digest.py at the base commit must FAIL; legacy guard test; fleet manifest tests
#   3. live, read-only: installed /usr/local/bin/pft-digest and /etc/pft-digest/page-set.txt == the clone's files,
#      `pft-digest ack check` OK, pft-integrity PASS on both hosts
# Nothing on either host is changed and nothing is sent (the suite sends to a stub ntfy). The 34 mutants run in
# digest/logs/01 (about 35 min); they are not repeated here.
#   bash digest/drill/fresh-clone.sh SHA 2>&1 | tee LOG
# REPO_URL overrides the clone source. The work dir is a new mktemp dir under ~/.cache, mode 755 (/tmp is noexec here).
set -uo pipefail
SHA="${1:?usage: fresh-clone.sh SHA}"
REPO_URL="${REPO_URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"
BASE=e265aedf4dfdac763c9d3dfce550c0b2da6f10a6   # main before acknowledgements
PROM_IMAGE="prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06"
export TZ=UTC
for t in git python3 ruff shellcheck docker sha256sum ssh; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/tmp"; export TMPDIR="$W/tmp"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
ME="$(id -un)"; HN="$(hostname)"
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"; RME="$(R id -un 2>/dev/null)"; RME="${RME:-$ME}"
red() { sed -u -E "s#$HOME#~#g; s#/home/$ME#~#g; s#/home/$RME#~#g; s#\b$ME\b#<user>#g; s#\b$RME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#LOOPBACK#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#LOOPBACK#127.0.0.1#g"; }
xs() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; local rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0
must() { "$@" || { FAILS=$((FAILS + 1)); echo "!! FAILED: $*" | red; }; }
mustfail() { if "$@"; then FAILS=$((FAILS + 1)); echo "!! PASSED but must FAIL: $*" | red; else echo "(failed as required)"; fi; }
promtool() { docker run --rm --network none --entrypoint promtool -v "$PWD/alerts:/w:ro" -w /w "$PROM_IMAGE" "$@"; }

echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | digest acknowledgements fresh-clone verification at $SHA"
echo "tools: $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | $(ruff --version)"
cd "$W" || exit 3
must xs "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q '$REPO_URL' repo"
cd repo || exit 3
must xs "git checkout -q $SHA && git rev-parse HEAD && git rev-parse origin/main"
must xs "git merge-base --is-ancestor $SHA origin/main && echo 'pin is on origin/main'"
must xs "test \"\$(git status --short | wc -l)\" = 0 && echo 'clean tree'"

echo; echo "== 1. changed files and logs"
must xs "git diff --stat $BASE $SHA -- digest alerts/digest.rules.yml alerts/digest.tests.yml alerts/prometheus.yml fleet/manifest.tsv rulecheck/pft-rulecheck.conf.example | tail -n 30"
must xs "sha256sum digest/pft_digest.py digest/install.sh digest/ack.tsv.example digest/systemd/pft-digest.service digest/tests/test_digest.py digest/tests/mutate.py digest/tests/record.sh digest/drill/live-run.sh alerts/digest.rules.yml alerts/digest.tests.yml"
if [ -f digest/logs/SHA256SUMS ]; then
  must xs "cd digest/logs && sha256sum -c --strict SHA256SUMS && echo \"\$(wc -l < SHA256SUMS) log files verified\""
fi

echo; echo "== 2. offline checks from the clone"
must xs "ruff format --check --no-cache --config digest/ruff.toml digest && ruff check --no-cache --config digest/ruff.toml digest"
must xs "shellcheck digest/install.sh digest/tests/record.sh digest/tests/test-legacy-guards.sh digest/drill/live-run.sh digest/drill/fresh-clone.sh && echo 'shellcheck: 5 files OK'"
must xs "python3 -B -m unittest -v digest/tests/test_digest.py 2>&1 | grep -E '^(test_|Ran |OK|FAILED)' | sed -E 's/ \\(digest\\.tests\\.test_digest\\.DigestTest[^)]*\\)//'"
must xs "promtool check rules digest.rules.yml"
must xs "promtool test rules digest.tests.yml"
git show "$BASE:digest/pft_digest.py" > "$W/base_digest.py"
echo "RED: the ack tests against pft_digest.py at $BASE (before acknowledgements) must FAIL"
mustfail xs "DIGEST_SCRIPT=$W/base_digest.py python3 -B -m unittest -k ack digest/tests/test_digest.py 2>&1 | grep -E '^(FAIL|ERROR):|^Ran |^OK|^FAILED' | sed -E 's/ \\(digest\\.tests\\.test_digest\\.DigestTest[^)]*\\)//'"
must xs "bash digest/tests/test-legacy-guards.sh 2>&1 | tail -n 3"
must xs "python3 -B -m pytest -q -p no:cacheprovider fleet/tests 2>&1 | tail -n 1"

echo; echo "== 3. live, read-only"
must xs "cmp digest/pft_digest.py /usr/local/bin/pft-digest && echo 'installed pft-digest == clone'"
must xs "cmp quiet-alerts/page-set.txt /etc/pft-digest/page-set.txt && echo 'installed page set == clone'"
must xs "sudo -n pft-digest ack check"
must xs "sudo -n pft-integrity verify | tail -n 1; R 'sudo -n pft-integrity verify | tail -n 1'"

echo; echo "FRESH CLONE fails=$FAILS"
[ "$FAILS" = 0 ]
