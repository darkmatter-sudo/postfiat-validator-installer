#!/usr/bin/env bash
# One purgefix case inside a fresh throwaway ubuntu:22.04 container (started by run-harness.sh).
# Usage: cases.sh CASE   with the tree under test at /t (read-only) and this folder at /h (read-only).
# Seeds what the installer leaves on a host (files from /t, the system user, units, data), runs the installer's
# uninstall, then prints one `check ...: ok|FAIL` line per assertion and `CASE <name> PASS|FAIL`; exit 0 PASS.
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
no_call() { ! grep -q -- "$1" "$SC_LOG"; }
only_calls() { [ "$(cat "$SC_LOG")" = "$1" ]; }  # the exact call list
nth() { grep -nxF -- "$1" "$SC_LOG" | head -1 | cut -d: -f1 | grep . || echo 0; }
after() { local a b; a="$(nth "$1")"; b="$(nth "$2")"; [ "$a" -gt 0 ] && [ "$b" -gt "$a" ]; }
snap() { find /etc /usr/local /var/lib -xdev -printf '%p %s %m %T@\n' 2>/dev/null | sort | sha256sum | cut -c1-16; }
gone() { local p; for p in "$@"; do if [ -e "$p" ] || [ -L "$p" ]; then echo "  still there: $p"; return 1; fi; done; }
there() { local p; for p in "$@"; do [ -e "$p" ] || { echo "  missing: $p"; return 1; }; done; }
user_gone() { ! getent passwd "$1" >/dev/null && ! getent group "$1" >/dev/null; }
user_there() { getent passwd "$1" >/dev/null; }
err_says() { grep -qF -- "$1" /tmp/err; }
run() { "$@" 2>/tmp/err; local rc=$?; sed 's/^/  stderr: /' /tmp/err; return "$rc"; }
SYSD=/etc/systemd/system
TEXT=/var/lib/pft-exporter/textfile

B_UNITS=("$SYSD/pft-budget-sampler.service" "$SYSD/pft-budget-collect.service" "$SYSD/pft-budget-collect.timer"
  "$SYSD/pft-budget-pull@.service" "$SYSD/pft-budget-pull@.timer")
B_CODE=(/usr/local/bin/pft-budget /usr/local/lib/pft-budget)
seed_budget() {  # what budget/install.sh --host validator (+ an earlier --pull install) leaves, without running it
  install -m 755 /t/budget/pft-budget.sh /usr/local/bin/pft-budget
  install -D -m 644 /t/budget/budget.py /usr/local/lib/pft-budget/budget.py
  sed 's/^HOST=.*/HOST=validator/' /t/budget/pft-budget.env.example > /etc/pft-budget.env; chmod 644 /etc/pft-budget.env
  useradd --system --no-create-home --home-dir /var/lib/pft-budget --shell /usr/sbin/nologin pft-budget
  install -d -m 755 -o pft-budget -g pft-budget /var/lib/pft-budget
  echo '{"ts": 1}' > /var/lib/pft-budget/heartbeat; echo '{"unit": "x"}' > /var/lib/pft-budget/runs.jsonl
  install -m 644 /t/budget/systemd/* "$SYSD/"
  install -d -m 755 "$TEXT"
  echo 'pft_budget_up{host="validator"} 1' > "$TEXT/pft_budget_validator.prom"
  echo 'other_addon_up 1' > "$TEXT/pft_other.prom"
  printf '%s\n' "textfile pft_budget_*.prom   15m   pft_budget_report_timestamp_seconds" \
    "require pft_budget_validator.prom" > /etc/pft-rulecheck.conf
}
H_UNITS=("$SYSD/pft-histarchive.service" "$SYSD/pft-histarchive-periodic.service" "$SYSD/pft-histarchive-periodic.timer")
H_CODE=(/usr/local/bin/pft-histarchive /usr/local/lib/pft-histarchive)
H_STATE=/var/lib/pft-histarchive
seed_histarchive() {  # what histarchive/install.sh --role archive leaves, without running it
  install -m 755 /t/histarchive/pft-histarchive.sh /usr/local/bin/pft-histarchive
  install -D -m 644 /t/histarchive/histarchive.py /usr/local/lib/pft-histarchive/histarchive.py
  install -D -m 644 /t/histarchive/lib_hashverify.py /usr/local/lib/pft-histarchive/lib_hashverify.py
  install -m 600 /dev/null /etc/pft-histarchive.env; printf 'HOST_LABEL=validator\nPEER_SSH=x\n' > /etc/pft-histarchive.env
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin pft-histarchive
  install -d -m 755 "$H_STATE"; install -d -m 700 "$H_STATE/outbox" "$H_STATE/replica"
  install -d -m 755 -o pft-histarchive -g pft-histarchive "$H_STATE/archive"
  echo '{"last": 1}' > "$H_STATE/archive/state.json"; echo '{}' > "$H_STATE/archive/MANIFEST.jsonl"
  install -m 600 /dev/null "$H_STATE/age.key"; echo 'AGE-SECRET-KEY-TEST-ONLY' > "$H_STATE/age.key"
  install -m 644 /t/histarchive/systemd/* "$SYSD/"
  install -d -m 755 "$TEXT"
  echo 'pft_histarchive_verify_ok{host="validator"} 1' > "$TEXT/pft_histarchive.prom"
  echo 'other_addon_up 1' > "$TEXT/pft_other.prom"
}
sums() { find "$@" -type f -print0 2>/dev/null | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16; }

case "$CASE" in
  B1-control-budget-plain-uninstall)
    seed_budget; before="$(sums "${B_UNITS[@]}" "${B_CODE[@]}" /etc/pft-budget.env /var/lib/pft-budget)"
    run /t/budget/install.sh --uninstall; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "only call: disable --now collect.timer + sampler" only_calls "disable --now pft-budget-collect.timer pft-budget-sampler.service"
    check "no daemon-reload" no_call daemon-reload
    check "units, code, conf, data kept" there "${B_UNITS[@]}" "${B_CODE[@]}" /etc/pft-budget.env /var/lib/pft-budget/runs.jsonl
    check "kept files byte-identical ($before)" test "$(sums "${B_UNITS[@]}" "${B_CODE[@]}" /etc/pft-budget.env /var/lib/pft-budget)" = "$before"
    check "user pft-budget kept" user_there pft-budget
    check "own textfile removed" gone "$TEXT/pft_budget_validator.prom"
    check "rulecheck require line removed" bash -c '! grep -q "^require pft_budget_validator.prom" /etc/pft-rulecheck.conf'
    ;;
  B2-budget-purge)
    seed_budget
    run /t/budget/install.sh --uninstall --purge; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "disable --now collect.timer + sampler" has_call "disable --now pft-budget-collect.timer pft-budget-sampler.service"
    check "daemon-reload after the disable" after "disable --now pft-budget-collect.timer pft-budget-sampler.service" daemon-reload
    check "5 unit files removed" gone "${B_UNITS[@]}"
    check "code removed" gone "${B_CODE[@]}"
    check "conf removed" gone /etc/pft-budget.env
    check "data dir removed" gone /var/lib/pft-budget
    check "user + group pft-budget removed" user_gone pft-budget
    check "own textfile removed" gone "$TEXT/pft_budget_validator.prom"
    check "other add-on textfile kept" there "$TEXT/pft_other.prom"
    check "rulecheck require line removed" bash -c '! grep -q "^require pft_budget_validator.prom" /etc/pft-rulecheck.conf'
    ;;
  B3-budget-purge-alone-rejected)
    seed_budget; before="$(snap)"
    run /t/budget/install.sh --purge; rc=$?
    check "--purge alone: exit 3 (rc $rc)" test "$rc" -eq 3
    check "--purge alone: says it needs --uninstall" err_says "--purge needs --uninstall"
    run /t/budget/install.sh --pull sentry --uninstall --purge; rc=$?
    check "--pull --uninstall --purge: exit 3 (rc $rc)" test "$rc" -eq 3
    check "--pull --uninstall --purge: says host uninstall only" err_says "--purge is for the host uninstall only"
    calls
    check "no systemctl call" test ! -s "$SC_LOG"
    check "file tree unchanged (snapshot $before)" test "$(snap)" = "$before"
    check "user pft-budget kept" user_there pft-budget
    ;;
  B4-budget-purge-twice)
    seed_budget
    run /t/budget/install.sh --uninstall --purge; rc1=$?
    : > "$SC_LOG"
    run /t/budget/install.sh --uninstall --purge; rc=$?; calls
    check "first purge exit 0 (rc $rc1)" test "$rc1" -eq 0
    check "second purge exit 0 (rc $rc)" test "$rc" -eq 0
    check "second purge: no userdel error" bash -c '! grep -qi userdel /tmp/err'
    check "still all gone" gone "${B_UNITS[@]}" "${B_CODE[@]}" /etc/pft-budget.env /var/lib/pft-budget
    check "user + group still gone" user_gone pft-budget
    ;;
  B5-budget-purge-refused-with-pull-timer)
    seed_budget
    install -d "$SYSD/timers.target.wants"; ln -s "$SYSD/pft-budget-pull@.timer" "$SYSD/timers.target.wants/pft-budget-pull@sentry.timer"
    before="$(snap)"
    run /t/budget/install.sh --uninstall --purge; rc=$?; calls
    check "exit 3 (rc $rc)" test "$rc" -eq 3
    check "names the enabled pull timer" err_says "pull timer still enabled: pft-budget-pull@sentry.timer"
    check "no systemctl call" test ! -s "$SC_LOG"
    check "file tree unchanged (snapshot $before)" test "$(snap)" = "$before"
    ;;
  H1-control-histarchive-plain-uninstall)
    seed_histarchive; before="$(sums "${H_UNITS[@]}" "${H_CODE[@]}" /etc/pft-histarchive.env "$H_STATE")"
    run /t/histarchive/install.sh --uninstall; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "only call: disable --now periodic.timer + follower" only_calls "disable --now pft-histarchive-periodic.timer pft-histarchive.service"
    check "no daemon-reload" no_call daemon-reload
    check "units, code, conf, archive, age.key kept" there "${H_UNITS[@]}" "${H_CODE[@]}" /etc/pft-histarchive.env "$H_STATE/archive/state.json" "$H_STATE/age.key"
    check "kept files byte-identical ($before)" test "$(sums "${H_UNITS[@]}" "${H_CODE[@]}" /etc/pft-histarchive.env "$H_STATE")" = "$before"
    check "user pft-histarchive kept" user_there pft-histarchive
    check "own textfile removed" gone "$TEXT/pft_histarchive.prom"
    ;;
  H2-histarchive-purge)
    seed_histarchive
    run /t/histarchive/install.sh --uninstall --purge; rc=$?; calls
    check "exit 0 (rc $rc)" test "$rc" -eq 0
    check "daemon-reload after the disable" after "disable --now pft-histarchive-periodic.timer pft-histarchive.service" daemon-reload
    check "3 unit files removed" gone "${H_UNITS[@]}"
    check "code removed" gone "${H_CODE[@]}"
    check "conf removed" gone /etc/pft-histarchive.env
    check "archive, outbox, replica, age.key removed" gone "$H_STATE/archive" "$H_STATE/outbox" "$H_STATE/replica" "$H_STATE/age.key" "$H_STATE"
    check "user + group pft-histarchive removed" user_gone pft-histarchive
    check "own textfile removed" gone "$TEXT/pft_histarchive.prom"
    check "other add-on textfile kept" there "$TEXT/pft_other.prom"
    ;;
  H3-histarchive-purge-alone-rejected)
    seed_histarchive; before="$(snap)"
    run /t/histarchive/install.sh --purge; rc=$?; calls
    check "exit 3 (rc $rc)" test "$rc" -eq 3
    check "says it needs --uninstall" err_says "--purge needs --uninstall"
    check "no systemctl call" test ! -s "$SC_LOG"
    check "file tree unchanged (snapshot $before)" test "$(snap)" = "$before"
    check "user pft-histarchive kept" user_there pft-histarchive
    ;;
  H4-histarchive-purge-twice)
    seed_histarchive
    run /t/histarchive/install.sh --uninstall --purge; rc1=$?
    : > "$SC_LOG"
    run /t/histarchive/install.sh --uninstall --purge; rc=$?; calls
    check "first purge exit 0 (rc $rc1)" test "$rc1" -eq 0
    check "second purge exit 0 (rc $rc)" test "$rc" -eq 0
    check "second purge: no userdel error" bash -c '! grep -qi userdel /tmp/err'
    check "still all gone" gone "${H_UNITS[@]}" "${H_CODE[@]}" /etc/pft-histarchive.env "$H_STATE"
    check "user + group still gone" user_gone pft-histarchive
    ;;
  *) echo "unknown case $CASE" >&2; exit 2 ;;
esac
if [ "$fails" -eq 0 ]; then echo "CASE $CASE PASS"; exit 0; fi
echo "CASE $CASE FAIL ($fails failed checks)"; exit 1
