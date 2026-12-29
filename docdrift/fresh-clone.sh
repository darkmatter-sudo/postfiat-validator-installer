#!/usr/bin/env bash
# fresh-clone.sh: anonymous fresh-clone verification of one published commit of docdrift/.
# Usage: bash docdrift/fresh-clone.sh SHA
# Clones the public repo over HTTPS with no credentials into a new temp dir (under DOCDRIFT_CLONE_PARENT, default
# ~/.cache; not /tmp, which hardened hosts mount noexec), checks out SHA and runs, from the clone:
#   1. sha256sum -c docdrift/logs/SHA256SUMS when present (published logs, incl. the exported CI job log)
#   2. bash docdrift/redgreen.sh BASE SHA (base red, fix green, corpus, mutants, lint); must end RESULT fails=0
#   3. python3 -I docdrift/check_docdrift.py on the clone: exit 0, RESULT CLEAN open=0
# Temp paths, $HOME and the user name are redacted; the temp dir is removed afterwards.
# The last line ends `fails=N` (failed steps); exit 0 only if fails=0.
set -uo pipefail
sha="${1:?usage: bash docdrift/fresh-clone.sh SHA}"
base="${DOCDRIFT_BASE:-ef5f6506e4c232e6b3bdf13be4bd95e122ebb3a6}"
url="${DOCDRIFT_CLONE_URL:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}"   # override only for dry runs
parent="${DOCDRIFT_CLONE_PARENT:-${XDG_CACHE_HOME:-$HOME/.cache}}"
mkdir -p "$parent" || exit 2
work="$(mktemp -d "$parent/docdrift-clone-XXXXXX")"
trap 'rm -rf "$work"' EXIT
red() { sed -e "s#$work#<clone>#g" -e "s#$HOME#<home>#g" -e "s#$(id -un)#<user>#g"; }
fails=0
step() {   # NAME RC
  if [ "$2" = 0 ]; then echo "STEP ok   $1"; else fails=$((fails + 1)); echo "STEP FAIL $1 (rc=$2)"; fi
}
cd "$work" || exit 2
echo "docdrift fresh clone - $(date -u +%FT%TZ) - $url @ $sha"
echo
echo "\$ GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q $url repo"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" repo || { echo "clone failed"; exit 1; }
cd repo || exit 2
echo "\$ git checkout -q $sha"
git checkout -q "$sha" || { echo "checkout failed"; exit 1; }
echo "HEAD $(git rev-parse HEAD) | $(git log -1 --format='%an <%ae> %cI %s' | cut -c1-120)"
sha256sum docdrift/check_docdrift.py docdrift/tests/test_docdrift.py docdrift/redgreen.sh docdrift/allow.tsv | sed 's/^/  /'
echo
echo "== 1. published log checksums"
if [ -f docdrift/logs/SHA256SUMS ]; then
  echo "\$ (cd docdrift/logs && sha256sum -c SHA256SUMS)"
  (cd docdrift/logs && sha256sum -c SHA256SUMS); step "sha256sum -c docdrift/logs/SHA256SUMS ($(wc -l < docdrift/logs/SHA256SUMS) files)" $?
else
  echo "no docdrift/logs/SHA256SUMS at this commit"
fi
echo
echo "== 2. red-green"
echo "\$ bash docdrift/redgreen.sh $base $sha"
bash docdrift/redgreen.sh "$base" "$sha" 2>&1 | red; step "docdrift/redgreen.sh" "${PIPESTATUS[0]}"
echo
echo "== 3. corpus scan of the clone"
echo "\$ python3 -I docdrift/check_docdrift.py"
out="$(python3 -I docdrift/check_docdrift.py 2>&1)"; rc=$?
grep -E '^DRIFT|^RESULT' <<<"$out" | red
[ "$rc" = 0 ] && grep -q '^RESULT CLEAN: .* open=0 ' <<<"$out"; step "check_docdrift.py exit $rc, RESULT CLEAN open=0" $?
echo
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) fails=$fails"
[ "$fails" = 0 ]
