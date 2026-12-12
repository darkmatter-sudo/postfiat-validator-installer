#!/usr/bin/env bash
# per-alert amtool routing at a pinned commit, from an anonymous clone (task_c8b01 verification); usage: bash quiet-alerts/drill/routes-verify.sh
set -uo pipefail
PIN=cbdf266459896e910b102dfa69ffc3e86a643d63
IMG=prom/alertmanager:v0.35.0@sha256:e638797febd034838eca8b98cdbd46f951e9bf7f178777aa8669167406a9946c
H=$(hostname); U=$(id -un); RH=$(ssh -n relay hostname 2>/dev/null || echo x-no-relay-x)
red() { sed -e "s#$HOME#~#g" -e "s#$H#<host>#g" -e "s#$RH#<host>#g" -e "s#\b$U\b#<user>#g"; }
x() { echo "\$ $*" | red; eval "$*" 2>&1 | red; local rc=${PIPESTATUS[0]}; echo "(exit $rc)"; echo; return "$rc"; }
fails=0
echo "quiet-alerts per-alert amtool routes - $(date -u +%FT%TZ) - pin $PIN"
W=$(mktemp -d -p "$HOME/.cache"); chmod 755 "$W"
x "git clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git $W/r && cd $W/r && git checkout -q $PIN && git rev-parse HEAD" || fails=$((fails+1))
cd "$W/r" || exit 2
x "sha256sum alerts/alertmanager.yml alertcov/intent.tsv quiet-alerts/page-set.txt"
x "git diff --stat dda2b360e87d9ec517f1677cdff1d32e4da20b01 $PIN -- alerts/alertmanager.yml alertcov/ alerts/postfiat.rules.yml alerts/imagescan.rules.yml && echo 'no change to routing inputs since the 06-alertcov.log HEAD dda2b36'"
x "grep -n -A6 'alert: PFTNodeNotFull\$' alerts/postfiat.rules.yml | grep -E 'alert:|severity|page'"
x "grep -n -A6 'alert: PFTDiskWillFillIn24h\$' alerts/postfiat.rules.yml | grep -E 'alert:|severity|page'"
x "grep -n -A6 'alert: PFTImagescanFixableHighCritical\$' alerts/imagescan.rules.yml | grep -E 'alert:|severity|page|notify'"
check() { # want, label args...
  local want=$1; shift
  local out; out=$(docker run --rm --network none --entrypoint amtool -v ./alerts:/w:ro "$IMG" config routes test --config.file=/w/alertmanager.yml "$@" 2>&1); local rc=$?
  echo "\$ docker run --rm --network none --entrypoint amtool -v ./alerts:/w:ro $IMG config routes test --config.file=/w/alertmanager.yml $*"
  echo "$out" | red; echo "(exit $rc)"
  if [ "$rc" -eq 0 ] && [ "$out" = "$want" ]; then echo "ROUTE ok   -> $want"; else echo "ROUTE FAIL want $want got '$out'"; fails=$((fails+1)); fi
  echo
}
check page  alertname=PFTNodeNotFull severity=warning page=yes instance=node:9877
check digest alertname=PFTDiskWillFillIn24h severity=warning instance=node:9877
check digest alertname=PFTImagescanFixableHighCritical severity=warning
echo "control: the same page alert without its page label must NOT reach the page receiver"
check digest alertname=PFTNodeNotFull severity=warning instance=node:9877
x "python3 -I alertcov/check_alertcov.py --root . --rows | grep -E '^alert	|^PFTNodeNotFull	|^PFTDiskWillFillIn24h	|^PFTImagescanFixableHighCritical	|^SUMMARY'"
cd / && rm -rf "$W"
echo "RESULT fails=$fails"
exit $(( fails > 0 ))
