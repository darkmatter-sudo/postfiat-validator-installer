#!/usr/bin/env bash
# One rollbackgc/dockerdisk uninstall case inside a fresh throwaway ubuntu:22.04 container (run-harness.sh).
# Usage: case.sh CASE   with the tree under test at /t (read-only) and ../../uninstfix at /u (read-only).
# Prints one `check ...: ok|FAIL` line per assertion and `CASE <name> PASS|FAIL`; exit 0 PASS, 1 FAIL.
set -uo pipefail
CASE="${1:?case}"
export SC_LOG=/tmp/sc.log JW_LOG=/tmp/jw.log
install -m 755 /u/stub-systemctl /usr/local/bin/systemctl
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n' "$JW_LOG" > /usr/local/bin/pft-jobwatch  # call recorder
chmod 755 /usr/local/bin/pft-jobwatch
: > "$SC_LOG"; : > "$JW_LOG"
fails=0
check() {  # check DESCRIPTION COMMAND... : ok when the command succeeds
  local d="$1"; shift
  if "$@"; then echo "check $d: ok"; else echo "check $d: FAIL"; fails=$((fails + 1)); fi
}
has() { grep -qxF -- "$2" "$1"; }
TEXT=/var/lib/pft-exporter/textfile
seed() {  # seed ADDON HOST : what ADDON/install.sh --host HOST leaves (code, conf, textfile, rulecheck lines)
  install -m 755 "/t/$1/pft-$1.sh" "/usr/local/bin/pft-$1"
  install -D -m 644 "/t/$1/pft_$1.py" "/usr/local/lib/pft-$1/pft_$1.py"
  printf 'HOST=%s\n' "$2" > "/etc/pft-$1.env"
  install -d -m 755 "$TEXT"; echo "pft_$1_up{host=\"$2\"} 1" > "$TEXT/pft_$1_$2.prom"
  printf 'require pft_%s_%s.prom\n' "$1" "$2" > /etc/pft-rulecheck.conf
}
case "$CASE" in
  J1-rollbackgc-uninstall-forgets-collect-timer|J3-control-dockerdisk-uninstall)
    a=rollbackgc; [ "${CASE#J3}" = "$CASE" ] || a=dockerdisk
    seed "$a" validator
    "/t/$a/install.sh" --uninstall; rc=$?
    sed 's/^/  sc: /' "$SC_LOG"; sed 's/^/  jw: /' "$JW_LOG"
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "collect timer disabled" has "$SC_LOG" "disable --now pft-$a-collect.timer"
    check "textfile removed" test ! -e "$TEXT/pft_${a}_validator.prom"
    check "rulecheck require line removed" test ! -s /etc/pft-rulecheck.conf
    check "pft-jobwatch forget pft-$a-collect.timer" has "$JW_LOG" "forget pft-$a-collect.timer"
    check "pft-jobwatch collect after forget" has "$JW_LOG" "collect"
    check "code and conf kept (README Uninstall)" test -x "/usr/local/bin/pft-$a" -a -f "/etc/pft-$a.env"
    ;;
  J2-rollbackgc-pull-uninstall-forgets-pull-timer)
    install -d -m 755 "$TEXT"; echo x > "$TEXT/pft_rollbackgc_sentry.prom"
    printf 'require pft_rollbackgc_sentry.prom\n' > /etc/pft-rulecheck.conf
    /t/rollbackgc/install.sh --pull sentry --uninstall; rc=$?
    sed 's/^/  sc: /' "$SC_LOG"; sed 's/^/  jw: /' "$JW_LOG"
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "pull timer disabled" has "$SC_LOG" "disable --now pft-rollbackgc-pull@sentry.timer"
    check "pulled textfile removed" test ! -e "$TEXT/pft_rollbackgc_sentry.prom"
    check "pft-jobwatch forget pft-rollbackgc-pull@sentry.timer" has "$JW_LOG" "forget pft-rollbackgc-pull@sentry.timer"
    ;;
  *) echo "unknown case $CASE" >&2; exit 2 ;;
esac
echo "CASE $CASE $([ "$fails" -eq 0 ] && echo PASS || echo FAIL)"
[ "$fails" -eq 0 ]
