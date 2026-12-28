#!/usr/bin/env bash
# fresh-clone.sh: anonymous fresh-clone verification of one published commit of netwatch/.
# Usage: bash netwatch/fresh-clone.sh SHA [OUTDIR]
# Clones the public repo over HTTPS with no credentials into a new temp dir (under NETWATCH_CLONE_PARENT, default
# ~/.cache; not /tmp, which hardened hosts mount noexec), checks out SHA and runs, from the clone:
#   1. sha256sum -c netwatch/SHA256SUMS (code) and, when present, netwatch/logs/SHA256SUMS (published logs)
#   2. shellcheck -x on every netwatch shell script
#   3. bash netwatch/tests/run-tests.sh (shellcheck, ruff, pytest fixtures, promtool check/test rules, check metrics)
#   4. python3 -u netwatch/tests/mutants.py (control must pass, every mutant must be killed)
#   5. registration: uninstcheck --addon netwatch (open=0), runbookcheck (open=0), the alertstats digest-list test,
#      fleet manifest coverage, rebuild/tests/test_rebuild.py, and a unique stack.list ORDER
#   6. when present (evidence commits), the recorded drill log ends "PASS fails=0"
# Per-mutant logs go to OUTDIR/mutants/ when OUTDIR is given. Temp paths, $HOME and the user name are redacted;
# the temp dir is removed afterwards. The last line ends `fails=N` (failed steps); exit 0 only if fails=0.
set -uo pipefail
sha="${1:?usage: bash netwatch/fresh-clone.sh SHA [OUTDIR]}"
outdir="${2:-}"
url="${NETWATCH_CLONE_URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"   # override only for dry runs
parent="${NETWATCH_CLONE_PARENT:-${XDG_CACHE_HOME:-$HOME/.cache}}"
mkdir -p "$parent" || exit 2
[ -z "$outdir" ] || { mkdir -p "$outdir/mutants" && outdir="$(cd "$outdir" && pwd)"; } || exit 2
work="$(mktemp -d "$parent/netwatch-clone-XXXXXX")"
trap 'rm -rf "$work"' EXIT
red() {
  sed -e "s#$work#<clone>#g" -e "s#$HOME#<home>#g" -e "s#/tmp/netwatch-mut\.[A-Za-z0-9_]*#<scratch>#g" \
    -e "s#/tmp/pytest-of-[^/']*/#<pytest-tmp>/#g" -e "s#$(id -un)#<user>#g"
}
fails=0
step() {   # NAME RC
  if [ "$2" = 0 ]; then echo "STEP ok   $1"; else fails=$((fails + 1)); echo "STEP FAIL $1 (rc=$2)"; fi
}
cd "$work" || exit 2
echo "netwatch fresh clone - $(date -u +%FT%TZ) - $url @ $sha"
echo
echo "\$ GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q $url repo"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" repo || { echo "clone failed"; exit 1; }
cd repo || exit 2
echo "\$ git checkout -q $sha"
git checkout -q "$sha" || { echo "checkout failed"; exit 1; }
echo "HEAD $(git rev-parse HEAD) | $(git log -1 --format='%an <%ae> %cI %s')"
echo
echo "== 1. checksums"
echo "\$ sha256sum -c netwatch/SHA256SUMS"
sha256sum -c netwatch/SHA256SUMS; step "sha256sum -c netwatch/SHA256SUMS ($(wc -l < netwatch/SHA256SUMS) files)" $?
if [ -f netwatch/logs/SHA256SUMS ]; then
  echo "\$ sha256sum -c netwatch/logs/SHA256SUMS"
  sha256sum -c netwatch/logs/SHA256SUMS; step "sha256sum -c netwatch/logs/SHA256SUMS ($(wc -l < netwatch/logs/SHA256SUMS) files)" $?
fi
echo
echo "== 2. shellcheck"
mapfile -t sh < <(git ls-files 'netwatch/*.sh' 'netwatch/**/*.sh')
echo "\$ shellcheck -x ${sh[*]}"
shellcheck -x "${sh[@]}"; step "shellcheck ${#sh[@]} scripts" $?
echo
echo "== 3. offline suite"
echo "\$ bash netwatch/tests/run-tests.sh"
bash netwatch/tests/run-tests.sh 2>&1 | red; step "netwatch/tests/run-tests.sh" "${PIPESTATUS[0]}"
echo
echo "== 4. mutants"
echo "\$ python3 -u netwatch/tests/mutants.py ${outdir:+<outdir>/mutants}"
python3 -u netwatch/tests/mutants.py ${outdir:+"$work/mut"} 2>&1 | red; step "netwatch/tests/mutants.py" "${PIPESTATUS[0]}"
if [ -n "$outdir" ]; then
  for f in "$work"/mut/*.log; do
    dst="$outdir/mutants/${f##*/}"
    red < "$f" > "$dst"
  done
fi
echo
echo "== 5. registration"
echo "\$ python3 -I uninstcheck/check_uninst.py --addon netwatch"
python3 -I uninstcheck/check_uninst.py --addon netwatch 2>&1 | red; step "uninstcheck --addon netwatch" "${PIPESTATUS[0]}"
echo "\$ python3 -I runbookcheck/check_runbook.py | grep -E 'netwatch|PFTNet|SUMMARY'"
python3 -I runbookcheck/check_runbook.py > "$work/rb.txt" 2>&1; rb=$?
grep -E 'netwatch|PFTNet|SUMMARY' "$work/rb.txt" | red; step "runbookcheck" "$rb"
echo "\$ python3 -m pytest -q -p no:cacheprovider alertstats/tests/test_digest_list.py fleet/tests/test_manifest_coverage.py"
PYTHONDONTWRITEBYTECODE=1 python3 -m pytest -q -p no:cacheprovider alertstats/tests/test_digest_list.py \
  fleet/tests/test_manifest_coverage.py 2>&1 | red | tail -2
step "alertstats digest list (PFTAlertFlapping), fleet manifest coverage" "${PIPESTATUS[0]}"
echo "\$ python3 -B rebuild/tests/test_rebuild.py | tail -1"
python3 -B rebuild/tests/test_rebuild.py > "$work/rebuild.txt" 2>&1; rr=$?
tail -1 "$work/rebuild.txt" | red; step "rebuild stack.list tests" "$rr"
echo "\$ awk '!/^#/&&NF{print \$1}' rebuild/stack.list | sort | uniq -d; grep -E '^[0-9]+ netwatch ' rebuild/stack.list"
dup="$(awk '!/^#/&&NF{print $1}' rebuild/stack.list | sort | uniq -d)"; echo "duplicate ORDER numbers: ${dup:-none}"
grep -E '^[0-9]+ netwatch ' rebuild/stack.list
[ -z "$dup" ] && grep -qE '^[0-9]+ netwatch ' rebuild/stack.list; step "stack.list: netwatch present, ORDER numbers unique" $?
if [ -f netwatch/logs/01-overflow-drill.log ]; then
  echo
  echo "== 6. recorded drill log"
  echo "\$ grep -c '^CHECK FAIL' netwatch/logs/01-overflow-drill.log; tail -1 netwatch/logs/01-overflow-drill.log"
  grep -c '^CHECK FAIL' netwatch/logs/01-overflow-drill.log; tail -1 netwatch/logs/01-overflow-drill.log
  [ "$(grep -c '^CHECK FAIL' netwatch/logs/01-overflow-drill.log)" = 0 ] && grep -q 'PASS fails=0$' netwatch/logs/01-overflow-drill.log
  step "01-overflow-drill.log: 0 CHECK FAIL, ends PASS fails=0" $?
fi
echo
echo "FRESH CLONE $sha fails=$fails"
exit "$((fails > 0))"
