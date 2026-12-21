#!/usr/bin/env bash
# before: recorded read-only BEFORE capture for journalcap on both hosts (validator = this host, sentry = `ssh relay`).
# Nothing is changed on either host. For each host: the committed journalcap files are copied to a fresh temp dir
# (sha256 printed), then journald config, journal disk use, logship units/caps, and `pft-journalcap audit` (text,
# facts saved). The facts files are copied back to OUT (default ../data) so anyone can re-grade them offline.
# Output is redacted on the way out (user name, both hosts' addresses and host names via peerexpose/drill/redact.py,
# positive control first).
#   bash drill/before.sh 2>&1 | tee LOG        (as the agent user, from journalcap/; uses sudo -n and `ssh relay`)
# Env: RELAY (relay)  OUT (data)  TAG (before)  REDACT (../peerexpose/drill/redact.py)
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
RELAY="${RELAY:-relay}"; OUT="${OUT:-data}"; TAG="${TAG:-before}"
REDACT="${REDACT:-$HERE/../peerexpose/drill/redact.py}"
SEC="$(mktemp -d)"; chmod 700 "$SEC"; LIT="$SEC/literals.tsv"
trap 'rm -rf "$SEC"' EXIT
R() { ssh -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes "$RELAY" "$@"; }
{
  printf 'user\t%s\n' "$(id -un)"
  printf 'user\t%s\n' "$(hostname)"; printf 'user\t%s\n' "$(hostname -f 2>/dev/null)"
  printf 'user\t%s\n' "$(R hostname)"; printf 'user\t%s\n' "$(R 'hostname -f' 2>/dev/null)"
  printf 'user\t%s\n' "$(R 'id -un')"
  sudo -n sh -c '. /etc/pft-logship.env; printf "ip\t%s\nip\t%s\n" "$SELF_ADDR" "$PEER_ADDR"'
} | awk -F'\t' 'length($2) >= 3' | sort -u > "$LIT"; chmod 600 "$LIT"
red() { python3 -u "$REDACT" filter --literals "$LIT"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
FILES="journalcap_audit.py pft-journalcap.sh"

host_run() { # ROLE RUNNER(L|R)
  local role=$1 on=$2 dir mid
  run() { if [ "$on" = R ]; then R "$1"; else bash -c "$1"; fi; }
  x() { echo "\$ $*"; run "$*" 2>&1; local rc=$?; echo "[rc=$rc]"; return $rc; }
  echo; echo "=== $role ($(run 'date -u +%FT%TZ'))"
  dir="$(run 'mktemp -d')"
  # shellcheck disable=SC2086
  tar -cf - $FILES | run "tar -xf - -C $dir"
  x "cd $dir && sha256sum $FILES"
  x "cd $dir && bash pft-journalcap.sh version"
  x "systemd-analyze cat-config systemd/journald.conf | grep -Ev '^(#|$)'"
  x "ls /etc/systemd/journald.conf.d/ /etc/systemd/journald@*.conf 2>/dev/null | sed 's/^/  /'"
  x "sudo -n journalctl --disk-usage"
  x "TZ=UTC systemctl is-active systemd-journal-upload.service systemd-journal-remote.socket pft-logship-vacuum.timer pft-logship-check.timer 'pft-logship-dockerlog@*' | sort | uniq -c"
  x "grep -h '^ExecStart' /etc/systemd/system/pft-logship-vacuum.service"
  x "TZ=UTC systemctl show -p LogNamespace,SyslogIdentifier 'pft-logship-dockerlog@*'"
  x "sudo -n pft-logship lag"
  x "cd $dir && sudo -n bash pft-journalcap.sh audit --save-facts $dir/facts.json"
  local rc
  rc="$(run "cd $dir && sudo -n bash pft-journalcap.sh audit >/dev/null 2>&1; echo \$?")"
  # the BEFORE state is expected to FAIL the audit (rc 1); rc 2 would mean the audit itself broke
  run "sudo -n cat $dir/facts.json" > "$OUT/$TAG-$role.json"
  check "$role audit ran (rc $rc in 0/1, not 2)" "$([ "$rc" = 0 ] || [ "$rc" = 1 ]; echo $?)"
  python3 -I journalcap_audit.py grade "$OUT/$TAG-$role.json" > "$SEC/regrade.txt"
  echo "offline re-grade of $OUT/$TAG-$role.json: $(tail -1 "$SEC/regrade.txt") ($(sha256sum < "$OUT/$TAG-$role.json" | cut -c1-16))"
  mid="$(run 'cat /etc/machine-id')"
  check "$role facts file has numbers only (no path, machine id)" \
    "$(! grep -Eq "/|$mid" "$OUT/$TAG-$role.json"; echo $?)"
  run "sudo -n rm -rf $dir"
}

{
  echo "journalcap BEFORE capture - $(date -u +%FT%TZ) - repo HEAD $(git rev-parse HEAD) - tree $(git status --short . | wc -l) uncommitted"
  python3 -u "$REDACT" control --literals "$LIT" | tail -1
  mkdir -p "$OUT"
  host_run validator L
  host_run sentry R
  echo; echo "RESULT fails=$FAILS"
} 2>&1 | red
