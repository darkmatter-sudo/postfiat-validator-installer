#!/usr/bin/env bash
# One installer case inside a fresh throwaway ubuntu:22.04 container (started by run-harness.sh).
# Usage: cases.sh CASE   with the tree under test at /t (read-only) and this folder at /h (read-only).
# Prints one `check ...: ok|FAIL` line per assertion and `CASE <name> PASS|FAIL`; exit 0 PASS, 1 FAIL.
set -uo pipefail
CASE="${1:?case}"
export SC_LOG=/tmp/sc.log
install -m 755 /h/stub-systemctl /usr/local/bin/systemctl
: > "$SC_LOG"
fails=0
check() {  # check DESCRIPTION COMMAND... : ok when the command succeeds
  local d="$1"; shift
  if "$@"; then echo "check $d: ok"; else echo "check $d: FAIL"; fails=$((fails + 1)); fi
}
calls() { sed 's/^/  sc: /' "$SC_LOG"; }
has_call() { grep -qxF -- "$1" "$SC_LOG"; }
# line number of the first call equal to $1 (0 if none)
nth() { grep -nxF -- "$1" "$SC_LOG" | head -1 | cut -d: -f1 | grep . || echo 0; }
after() { local a b; a="$(nth "$1")"; b="$(nth "$2")"; [ "$a" -gt 0 ] && [ "$b" -gt "$a" ]; }
snap() { find /etc /usr/local /var/lib -xdev -printf '%p %s %m %T@\n' 2>/dev/null | sort | sha256sum | cut -c1-16; }
SYSD=/etc/systemd/system
TEXT=/var/lib/pft-exporter/textfile

seed_vulnscan() {  # what vulnscan/install.sh leaves on a host (without OpenSCAP and the first scan)
  install -m 755 /t/vulnscan/pft-vulnscan.sh /usr/local/bin/pft-vulnscan
  install -m 644 /t/vulnscan/systemd/pft-vulnscan.service /t/vulnscan/systemd/pft-vulnscan.timer "$SYSD/"
  install -d -m 755 "$TEXT"; echo 'pft_vulnscan_up{host="validator"} 1' > "$TEXT/pft_vulnscan_validator.prom"
}

case "$CASE" in
  V1-vulnscan-uninstall-removes-heal)
    seed_vulnscan
    install -m 644 /t/vulnscan/systemd/pft-vulnscan-heal.service "$SYSD/"
    /t/vulnscan/install.sh --uninstall; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "timer disabled" has_call "disable --now pft-vulnscan.timer"
    check "heal unit stopped" has_call "stop pft-vulnscan-heal.service"
    check "heal unit disabled" has_call "disable pft-vulnscan-heal.service"
    check "heal unit file removed" test ! -e "$SYSD/pft-vulnscan-heal.service"
    check "daemon-reload after the heal unit stop" after "stop pft-vulnscan-heal.service" "daemon-reload"
    check "heal unit LoadState not-found" test "$(systemctl show -p LoadState --value pft-vulnscan-heal.service)" = not-found
    check "textfile removed" test ! -e "$TEXT/pft_vulnscan_validator.prom"
    ;;
  V2-control-vulnscan-uninstall-without-heal-unit)
    seed_vulnscan
    /t/vulnscan/install.sh --uninstall; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "timer disabled" has_call "disable --now pft-vulnscan.timer"
    check "textfile removed" test ! -e "$TEXT/pft_vulnscan_validator.prom"
    check "script kept (documented)" test -x /usr/local/bin/pft-vulnscan
    ;;
  V3-control-vulnscan-pull-uninstall)
    install -d -m 755 "$TEXT"; echo x > "$TEXT/pft_vulnscan_sentry.prom"
    install -m 644 /t/vulnscan/systemd/pft-vulnscan-pull.service /t/vulnscan/systemd/pft-vulnscan-pull.timer "$SYSD/"
    /t/vulnscan/install.sh --pull --uninstall; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "pull timer disabled" has_call "disable --now pft-vulnscan-pull.timer"
    check "pulled textfile removed" test ! -e "$TEXT/pft_vulnscan_sentry.prom"
    # shellcheck disable=SC2016 # expanded by the inner bash
    check "no heal unit call" bash -c '! grep -q pft-vulnscan-heal "$SC_LOG"'
    ;;
  P1-patch-uninstall-removes-unit-and-binary)
    /t/patch/install.sh > /dev/null; : > "$SC_LOG"
    echo "# operator hosts" >> /etc/pft-patch/hosts.conf; before="$(sha256sum < /etc/pft-patch/hosts.conf)"
    /t/patch/install.sh --uninstall; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "resume unit disabled" has_call "disable --now pft-patch-resume.service"
    check "unit file removed" test ! -e "$SYSD/pft-patch-resume.service"
    check "binary removed" test ! -e /usr/local/sbin/pft-patch
    check "daemon-reload after the disable" after "disable --now pft-patch-resume.service" "daemon-reload"
    check "hosts.conf kept unchanged" test "$(sha256sum < /etc/pft-patch/hosts.conf)" = "$before"
    check "run dir kept" test -d /var/lib/pft-patch/run
    ;;
  P2-patch-uninstall-refuses-with-resume-json)
    /t/patch/install.sh > /dev/null
    echo '{"step":"post"}' > /var/lib/pft-patch/run/resume.json; : > "$SC_LOG"; before="$(snap)"
    /t/patch/install.sh --uninstall; rc=$?; calls
    check "exit 3 (rc $rc)" test "$rc" -eq 3
    check "no systemctl call" test ! -s "$SC_LOG"
    check "file tree unchanged (snapshot $before)" test "$(snap)" = "$before"
    check "unit + binary still there" test -e "$SYSD/pft-patch-resume.service" -a -x /usr/local/sbin/pft-patch
    ;;
  P3-patch-uninstall-host-only)
    /t/patch/install.sh --host-only > /dev/null; : > "$SC_LOG"
    /t/patch/install.sh --uninstall; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "binary removed" test ! -e /usr/local/sbin/pft-patch
    check "daemon-reload" has_call "daemon-reload"
    ;;
  P4-control-patch-install)
    /t/patch/install.sh; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "binary installed" test -x /usr/local/sbin/pft-patch
    # shellcheck disable=SC2016 # expanded by the inner bash
    check "unit installed + enabled" bash -c 'test -e /etc/systemd/system/pft-patch-resume.service && grep -qx "enable pft-patch-resume.service" "$SC_LOG"'
    check "hosts.conf written" test -e /etc/pft-patch/hosts.conf
    ;;
  *) echo "unknown case $CASE" >&2; exit 2 ;;
esac
if [ "$fails" -eq 0 ]; then echo "CASE $CASE PASS"; exit 0; fi
echo "CASE $CASE FAIL ($fails failed checks)"; exit 1
