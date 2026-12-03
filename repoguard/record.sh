#!/usr/bin/env bash
# record.sh: one recorded repoguard run for the published logs. Run from anywhere inside the checkout.
# Usage: REPOGUARD_TOKEN=... bash repoguard/record.sh LABEL [--full]
#   LABEL   name printed in the header and the last line (e.g. 01-baseline)
#   --full  also run pytest, ruff check + format --check, shellcheck and pft-pubscan on HEAD
# Live part (read-only GETs only): the checker with REPOGUARD_TOKEN (admin view: G2/G3 need it; the token is never
# printed), the checker anonymously, and anonymous curl readbacks of each repo's default-branch rules and rulesets
# plus authenticated `gh api` readbacks of the admin-only parts (bypass actors, G2, G3). Offline part: both
# committed fixtures.
# Exit: the authenticated live checker's exit code, or 1 when an offline/--full step fails.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
label="${1:?usage: bash repoguard/record.sh LABEL [--full]}"; shift
full=0
[ "${1:-}" = --full ] && full=1
REPOS=(darkmatter-sudo/postfiat-validator-installer darkmatter-sudo/pft-ledger-stats)
CHK=(python3 -I repoguard/check_repoguard.py)
step() { echo; echo "\$ $*"; "$@"; local rc=$?; echo "(exit $rc)"; return "$rc"; }

echo "repoguard run $label - $(date -u +%FT%TZ)"
echo "checkout HEAD $(git rev-parse HEAD) | working tree: $(git status --porcelain | wc -l) changed/untracked path(s)"
git status --porcelain | sed 's/^/    /'
echo "python $(python3 -c 'import platform; print(platform.python_version())') | $(ruff --version) | pytest $(python3 -m pytest --version 2>&1 | awk '{print $2}') | $(shellcheck --version | sed -n 's/^version: /shellcheck /p')"
echo "auth: REPOGUARD_TOKEN $([ -n "${REPOGUARD_TOKEN:-}" ] && echo 'set (value not printed)' || echo 'NOT set')"
sha256sum repoguard/check_repoguard.py repoguard/fixtures/*.json | sed 's/^/  /'

echo; echo "== live, authenticated (admin view)"
step "${CHK[@]}"; rc=$?
echo; echo "\$ ${CHK[*]} --format tsv 2>/dev/null"
"${CHK[@]}" --format tsv 2>/dev/null
echo; echo "== live, anonymous (G2/G3 and G1 bypass actors are admin-only, so UNKNOWN here is expected)"
step "${CHK[@]}" --anonymous

echo; echo "== readbacks"
for r in "${REPOS[@]}"; do
  echo; echo "\$ curl -s https://api.github.com/repos/$r/rules/branches/main | jq -c 'map({type,ruleset_id})'   # anonymous"
  curl -s "https://api.github.com/repos/$r/rules/branches/main" | jq -c 'map({type,ruleset_id})'
  for id in $(curl -s "https://api.github.com/repos/$r/rules/branches/main" | jq -r '.[].ruleset_id' | sort -u); do
    echo "\$ curl -s https://api.github.com/repos/$r/rulesets/$id | jq -c '{id,name,target,enforcement,conditions,rules,bypass_actors}'   # anonymous"
    curl -s "https://api.github.com/repos/$r/rulesets/$id" | jq -c '{id,name,target,enforcement,conditions,rules,bypass_actors}'
    echo "\$ gh api repos/$r/rulesets/$id --jq '{bypass_actors,current_user_can_bypass}'   # admin-only"
    gh api "repos/$r/rulesets/$id" --jq '{bypass_actors,current_user_can_bypass}' | jq -c .
  done
  echo "\$ gh api repos/$r --jq '.security_and_analysis | {secret_scanning,secret_scanning_push_protection}'   # admin-only"
  gh api "repos/$r" --jq '.security_and_analysis | {secret_scanning,secret_scanning_push_protection}' | jq -c .
  echo "\$ gh api -i repos/$r/vulnerability-alerts | head -1   # admin-only: 204 enabled, 404 disabled"
  gh api -i "repos/$r/vulnerability-alerts" 2>/dev/null | head -1
done

echo; echo "== offline fixtures"
for fw in allpass:0 baseline:1; do
  step "${CHK[@]}" --fixtures "repoguard/fixtures/${fw%:*}.json" --repo demo/tool --repo demo/data
  got=$?
  echo "fixture ${fw%:*}: expected exit ${fw#*:}, got $got -> $([ "$got" = "${fw#*:}" ] && echo OK || echo FAIL)"
  [ "$got" = "${fw#*:}" ] || rc=1
done

if [ "$full" = 1 ]; then
  echo; echo "== code checks"
  bt="$(mktemp -d /tmp/repoguard-XXXXXX)"   # neutral basetemp: no user name in recorded paths
  step python3 -m pytest -q -p no:cacheprovider --basetemp "$bt/t" repoguard/tests || rc=1
  rm -rf "$bt"
  step ruff check --no-cache repoguard || rc=1
  step ruff format --check --no-cache repoguard || rc=1
  step shellcheck repoguard/record.sh repoguard/fresh-clone.sh repoguard/compose-drill.sh install.sh || rc=1
  step pubscan/pft-pubscan --summary tree --repo . --rev HEAD || rc=1
fi
echo; echo "RECORD $label exit $rc"
exit "$rc"
