#!/usr/bin/env bash
# fresh-clone.sh: anonymous fresh-clone verification of one published commit of fswatch/.
# Usage: bash fswatch/fresh-clone.sh SHA [OUTDIR]
# Clones the public repo over HTTPS with no credentials into a new temp dir (under FSWATCH_CLONE_PARENT, default
# ~/.cache; not /tmp, which hardened hosts mount noexec), checks out SHA and runs, from the clone:
#   1. sha256sum -c fswatch/SHA256SUMS (code) and, when present, fswatch/logs/SHA256SUMS (published logs)
#   2. shellcheck -x on every fswatch shell script
#   3. bash fswatch/tests/run-tests.sh (shellcheck, ruff, pytest fixtures, promtool check/test rules, check metrics)
#   4. python3 -u fswatch/tests/mutants.py (control must pass, every mutant must be killed)
#   5. uninstcheck --addon fswatch (open=0) and runbookcheck (open=0)
#   6. the recorded two-host drill log at SHA ends "PASS fails=0"
# Per-mutant logs go to OUTDIR/mutants/ when OUTDIR is given. Temp paths, $HOME and the user name are redacted;
# the temp dir is removed afterwards. The last line ends `fails=N` (failed steps); exit 0 only if fails=0.
set -uo pipefail
sha="${1:?usage: bash fswatch/fresh-clone.sh SHA [OUTDIR]}"
outdir="${2:-}"
url="${FSWATCH_CLONE_URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"   # override only for dry runs
parent="${FSWATCH_CLONE_PARENT:-${XDG_CACHE_HOME:-$HOME/.cache}}"
mkdir -p "$parent" || exit 2
[ -z "$outdir" ] || { mkdir -p "$outdir/mutants" && outdir="$(cd "$outdir" && pwd)"; } || exit 2
work="$(mktemp -d "$parent/fswatch-clone-XXXXXX")"
trap 'rm -rf "$work"' EXIT
red() {
  sed -e "s#$work#<clone>#g" -e "s#$HOME#<home>#g" -e "s#/tmp/fswatch-mut\.[A-Za-z0-9_]*#<scratch>#g" \
    -e "s#/tmp/pytest-of-[^/']*/#<pytest-tmp>/#g" -e "s#$(id -un)#<user>#g"
}
fails=0
step() {   # NAME RC
  if [ "$2" = 0 ]; then echo "STEP ok   $1"; else fails=$((fails + 1)); echo "STEP FAIL $1 (rc=$2)"; fi
}
cd "$work" || exit 2
echo "fswatch fresh clone - $(date -u +%FT%TZ) - $url @ $sha"
echo
echo "\$ GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q $url repo"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" repo || { echo "clone failed"; exit 1; }
cd repo || exit 2
echo "\$ git checkout -q $sha"
git checkout -q "$sha" || { echo "checkout failed"; exit 1; }
echo "HEAD $(git rev-parse HEAD) | $(git log -1 --format='%an <%ae> %cI %s')"
echo
echo "== 1. checksums"
echo "\$ sha256sum -c fswatch/SHA256SUMS"
sha256sum -c fswatch/SHA256SUMS; step "sha256sum -c fswatch/SHA256SUMS ($(wc -l < fswatch/SHA256SUMS) files)" $?
if [ -f fswatch/logs/SHA256SUMS ]; then
  echo "\$ sha256sum -c fswatch/logs/SHA256SUMS"
  sha256sum -c fswatch/logs/SHA256SUMS; step "sha256sum -c fswatch/logs/SHA256SUMS ($(wc -l < fswatch/logs/SHA256SUMS) files)" $?
fi
echo
echo "== 2. shellcheck"
mapfile -t sh < <(git ls-files 'fswatch/*.sh' 'fswatch/**/*.sh')
echo "\$ shellcheck -x ${sh[*]}"
shellcheck -x "${sh[@]}"; step "shellcheck ${#sh[@]} scripts" $?
echo
echo "== 3. offline suite"
echo "\$ bash fswatch/tests/run-tests.sh"
bash fswatch/tests/run-tests.sh 2>&1 | red; step "fswatch/tests/run-tests.sh" "${PIPESTATUS[0]}"
echo
echo "== 4. mutants"
echo "\$ python3 -u fswatch/tests/mutants.py ${outdir:+<outdir>/mutants}"
python3 -u fswatch/tests/mutants.py ${outdir:+"$work/mut"} 2>&1 | red; step "fswatch/tests/mutants.py" "${PIPESTATUS[0]}"
if [ -n "$outdir" ]; then
  for f in "$work"/mut/*.log; do
    dst="$outdir/mutants/${f##*/}"
    red < "$f" > "$dst"
  done
fi
echo
echo "== 5. uninstcheck + runbookcheck"
echo "\$ python3 -I uninstcheck/check_uninst.py --addon fswatch"
python3 -I uninstcheck/check_uninst.py --addon fswatch 2>&1 | red; step "uninstcheck --addon fswatch" "${PIPESTATUS[0]}"
echo "\$ python3 -I runbookcheck/check_runbook.py | grep -E 'fswatch|PFTFs|PFTInodes|SUMMARY'"
python3 -I runbookcheck/check_runbook.py > "$work/rb.txt" 2>&1; rb=$?
grep -E 'fswatch|PFTFs|PFTInodes|SUMMARY' "$work/rb.txt" | red; step "runbookcheck" "$rb"
echo
echo "== 6. recorded two-host drill log"
echo "\$ tail -3 fswatch/logs/01-two-host-drill.log"
tail -3 fswatch/logs/01-two-host-drill.log
grep -q 'PASS fails=0$' fswatch/logs/01-two-host-drill.log; step "01-two-host-drill.log ends PASS fails=0" $?
echo
echo "FRESH CLONE $sha fails=$fails"
exit "$((fails > 0))"
