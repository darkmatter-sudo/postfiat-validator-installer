#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands are single-quoted on purpose (they expand on the target host)
# feedmem-equiv.sh: byte-level equivalence of imagescan 1.1.0 and 1.1.1 scans (task_7e8e8ca6097d490a7ecc2a83beeb5b35).
# feedmem-run.sh compared a findings digest (equal on both hosts) and the whole last-scan.json minus generated_at,
# which also differed: feeds[].age_seconds counts from the scan's own clock, and the two scans ran minutes apart.
# Here both versions scan copies of ONE snapshot of the live feed cache with the clock pinned (PFT_IS_NOW), so the
# whole last-scan.json and the textfile must be byte-identical. OLD = pft-imagescan.sh at FROM (git show), NEW = the
# installed /usr/local/bin/pft-imagescan, which must equal pft-imagescan.sh at TO. Read-only outside scratch dirs.
# Usage (validator): FROM=<sha> TO=<sha> bash imagescan/drill/feedmem-equiv.sh 2>&1 | tee LOG
set -uo pipefail
FROM="${FROM:?}"; TO="${TO:?}"; FAILS=0
declare -A SCR
x() { echo "\$ $*" | sed -E 's#/home/[a-z0-9_-]+#~#g'; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | sed -E 's#/home/[a-z0-9_-]+#~#g; s/^/  /'; echo "  (exit $XRC)"; }
gate() { if [ "$1" = 0 ]; then echo "GATE PASS $2"; else echo "GATE FAIL $2"; FAILS=$((FAILS + 1)); fi; }
on() { local h="$1"; shift; if [ "$h" = validator ]; then bash -c "$*"; else ssh -o BatchMode=yes relay "$*" </dev/null; fi; }
on_in() { local h="$1"; shift; if [ "$h" = validator ]; then bash -c "$*"; else ssh -o BatchMode=yes relay "$*"; fi; }
cleanup() { for h in sentry validator; do [ -n "${SCR[$h]:-}" ] && on "$h" "sudo -n rm -rf -- ${SCR[$h]}"; done; }
trap cleanup EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"; cd "$REPO" || exit 3
NOW="$(date -u +%s)"
echo "feedmem-equiv FROM $FROM TO $TO - $(date -u +%FT%TZ) - PFT_IS_NOW=$NOW - runner sha256 $(sha256sum "${BASH_SOURCE[0]}" | cut -c1-16)"
WANT_NEW="$(git show "$TO:imagescan/pft-imagescan.sh" | sha256sum | cut -c1-64)"
x "git show $FROM:imagescan/pft-imagescan.sh | sha256sum | cut -c1-64; echo $WANT_NEW; git diff --stat $FROM $TO -- imagescan/imagescan_lib.py | tail -1 | grep -c . || true"
[ "$(tail -1 <<< "$XOUT")" = 0 ]; gate $? "imagescan_lib.py unchanged FROM..TO (both versions use the installed lib)"
for h in sentry validator; do
  echo "== $h"
  SCR[$h]="$(on "$h" 'mktemp -d "$HOME/.cache/t7e8e-eq.XXXXXX"')" || exit 1
  S="${SCR[$h]}"
  git show "$FROM:imagescan/pft-imagescan.sh" | on_in "$h" "cat > $S/old.sh"
  x "on $h 'sha256sum $S/old.sh /usr/local/bin/pft-imagescan | cut -c1-64'"
  [ "$(sed -n 2p <<< "$XOUT")" = "$WANT_NEW" ]; gate $? "$h: installed binary = TO"
  x "on $h 'sudo -n cp -a /var/cache/pft-imagescan $S/snap && sudo -n sha256sum $S/snap/feeds/feeds.json | cut -c1-16'"
  for v in old new; do
    if [ "$v" = old ]; then bin="bash $S/old.sh"; else bin=/usr/local/bin/pft-imagescan; fi
    x "on $h 'sudo -n cp -a $S/snap $S/$v && sudo -n mkdir -p $S/tf-$v && printf \"HOST_LABEL=$h\nCACHE_DIR=%s\nTEXTFILE_DIR=%s\n\" $S/$v $S/tf-$v | sudo -n tee $S/$v.env >/dev/null && sudo -n env PFT_IS_CONF=$S/$v.env PFT_IS_NOW=$NOW $bin scan --no-fetch | tail -1'"
  done
  x "on $h 'cd $S && sudo -n sha256sum old/last-scan.json new/last-scan.json tf-old/*.prom tf-new/*.prom | sed \"s#  .*/#  #\"'"
  a="$(sed -n 's/^\([0-9a-f]\{64\}\)  last-scan.json$/\1/p' <<< "$XOUT" | sort -u | wc -l)"
  p="$(grep -c '\.prom$' <<< "$XOUT")"; pu="$(grep '\.prom$' <<< "$XOUT" | cut -c1-64 | sort -u | wc -l)"
  [ "$a" = 1 ]; gate $? "$h: last-scan.json byte-identical (1.1.0 vs 1.1.1, same snapshot, same clock)"
  [ "$p" = 2 ] && [ "$pu" = 1 ]; gate $? "$h: textfile byte-identical"
  x "on $h 'sudo -n cmp $S/old/last-scan.json $S/new/last-scan.json && echo cmp-identical; sudo -n jq -r \".generated_at, (.images | length), ([.images[].counts.total // 0] | add)\" $S/new/last-scan.json'"
done
echo "RESULT: $FAILS gate(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
