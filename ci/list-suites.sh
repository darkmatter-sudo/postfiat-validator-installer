#!/usr/bin/env bash
# Inventory of what the CI gate checks, from `git ls-files` of the checkout (tracked files only, so local scratch
# never changes the matrix). Exclusions come from ci/exclude.tsv (KIND<TAB>PATH<TAB>REASON); every exclusion needs a
# reason and must name a path that exists.
#   ci/list-suites.sh shell        tracked shell scripts: every *.sh, plus extensionless files with a sh/bash
#                                   shebang outside logs/ folders
#   ci/list-suites.sh rules        tracked promtool unit-test files (*.tests.yml, tests.yml)
#   ci/list-suites.sh rulefiles    tracked Prometheus rule files (*.rules.yml)
#   ci/list-suites.sh pytest       top-level folders that hold test_*.py / *_test.py files, minus pytest exclusions
#   ci/list-suites.sh pytest-json  the same as a compact JSON array (the workflow's matrix)
#   ci/list-suites.sh scripts      script-style test files from ci/script-suites.tsv (run as python3 -u FILE)
#   ci/list-suites.sh excluded     the exclusions, one "KIND PATH" per line
# Exit 2 on a bad mode or a malformed/stale exclude.tsv.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
EXCL=ci/exclude.tsv
SCRIPTS=ci/script-suites.tsv

die() { printf 'list-suites: %s\n' "$1" >&2; exit 2; }

excluded() {   # KIND -> excluded paths of that kind
  awk -F'\t' -v k="$1" '!/^#/ && NF && $1 == k {print $2}' "$EXCL"
}

check_exclude() {
  local n=0 kind path reason
  while IFS=$'\t' read -r kind path reason; do
    n=$((n + 1))
    case "$kind" in ''|'#'*) continue ;; esac
    case "$kind" in shell|pytest|rules) ;; *) die "$EXCL:$n: unknown kind '$kind'" ;; esac
    if [ -z "$path" ] || [ -z "$reason" ]; then die "$EXCL:$n: needs KIND<TAB>PATH<TAB>REASON"; fi
    git ls-files --error-unmatch -- "$path" >/dev/null 2>&1 || die "$EXCL:$n: '$path' is not tracked"
  done < "$EXCL"
}

script_files() {   # tracked, and inside a folder the pytest matrix runs
  local f n=0
  while IFS=$'\t' read -r f _; do
    n=$((n + 1))
    case "$f" in ''|'#'*) continue ;; esac
    git ls-files --error-unmatch -- "$f" >/dev/null 2>&1 || die "$SCRIPTS:$n: '$f' is not tracked"
    printf '%s\n' "$f"
  done < "$SCRIPTS"
}

minus() {   # stdin minus the KIND exclusions (exact match)
  grep -vxF -f <(excluded "$1"; echo '//never-a-path//')
}

shell_files() {
  {
    git ls-files -- '*.sh'
    git ls-files | while IFS= read -r f; do
      case "$f" in *.*|*/logs/*|logs/*) continue ;; esac
      [ -f "$f" ] && head -n1 -- "$f" | grep -qE '^#!.*[/ ](ba|da)?sh([[:space:]]|$)' && printf '%s\n' "$f"
    done
  } | sort -u | minus shell
}

pytest_dirs() {
  git ls-files | grep -E '(^|/)(test_[^/]*|[^/]*_test)\.py$' | grep '/' | cut -d/ -f1 | sort -u | minus pytest
}

[ -f "$EXCL" ] || die "missing $EXCL"
check_exclude
case "${1:-}" in
  shell) shell_files ;;
  rules) git ls-files | grep -E '(^|/)([^/]+\.)?tests\.ya?ml$' | minus rules ;;
  rulefiles) git ls-files | grep -E '\.rules\.ya?ml$' ;;
  pytest) pytest_dirs ;;
  scripts) script_files ;;
  pytest-json) pytest_dirs | python3 -c 'import json,sys; print(json.dumps([l.strip() for l in sys.stdin if l.strip()]))' ;;
  excluded) awk -F'\t' '!/^#/ && NF {print $1, $2}' "$EXCL" ;;
  *) die "usage: ci/list-suites.sh shell|rules|rulefiles|pytest|pytest-json|scripts|excluded" ;;
esac
