#!/usr/bin/env bash
# live-cap: recorded live namespace-cap test (card step 3). Renders a throwaway journald namespace config with
# journalcap's own render_ns_conf (cap CAP_MB), copies it and drill/live-cap-host.sh to the host under test, runs it
# there (see that file for every check) and removes the copies. Output is redacted on the way out (user name, both
# hosts' addresses, host names and machine ids via peerexpose/drill/redact.py, positive control first).
#   bash drill/live-cap.sh sentry|validator 2>&1 | tee LOG      (as the agent user, from journalcap/; sudo -n, `ssh relay`)
# Env: RELAY (relay)  NS (jcaptest)  CAP_MB (64)  WRITE_MB (200)  REDACT (../peerexpose/drill/redact.py)
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
ROLE="${1:?usage: live-cap.sh sentry|validator}"
RELAY="${RELAY:-relay}"; NS="${NS:-jcaptest}"; CAP_MB="${CAP_MB:-64}"; WRITE_MB="${WRITE_MB:-200}"
REDACT="${REDACT:-$HERE/../peerexpose/drill/redact.py}"
SEC="$(mktemp -d -p "$HOME/.cache")"; chmod 700 "$SEC"; LIT="$SEC/literals.tsv"
trap 'rm -rf "$SEC"' EXIT
R() { ssh -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes "$RELAY" "$@"; }
{
  printf 'user\t%s\n' "$(id -un)"
  printf 'user\t%s\n' "$(hostname)"; printf 'user\t%s\n' "$(hostname -f 2>/dev/null)"
  printf 'user\t%s\n' "$(R hostname)"; printf 'user\t%s\n' "$(R 'hostname -f' 2>/dev/null)"
  printf 'user\t%s\n' "$(R 'id -un')"
  printf 'key\t%s\n' "$(cat /etc/machine-id)"; printf 'key\t%s\n' "$(R 'cat /etc/machine-id')"
  sudo -n sh -c '. /etc/pft-logship.env; printf "ip\t%s\nip\t%s\n" "$SELF_ADDR" "$PEER_ADDR"'
} | awk -F'\t' 'length($2) >= 3' | sort -u > "$LIT"; chmod 600 "$LIT"
red() { python3 -u "$REDACT" filter --literals "$LIT"; }

case "$ROLE" in
  sentry) run() { R "$1"; }; CONTAINER=postfiatd-sentry
    RPC="http://$(R "sudo -n docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $CONTAINER"):5005" ;;
  validator) run() { bash -c "$1"; }; CONTAINER=postfiatd; RPC=http://127.0.0.1:5005 ;;
  *) echo "unknown role $ROLE" >&2; exit 2 ;;
esac

# the namespace body comes from the same renderer apply uses, only the namespace name and cap differ
# shellcheck source=journalcap_apply.sh
. ./journalcap_apply.sh
NODE_NAMESPACE="$NS" NODE_MAX_USE="${CAP_MB}M" render_ns_conf > "$SEC/journald@$NS.conf"

{
  echo "journalcap live namespace-cap test ($ROLE) - $(date -u +%FT%TZ) - repo HEAD $(git rev-parse HEAD) - tree $(git status --short . | wc -l) uncommitted"
  python3 -u "$REDACT" control --literals "$LIT" | tail -1
  sha256sum journalcap_apply.sh drill/live-cap-host.sh
  dir="$(run 'mktemp -d')"
  tar -C "$SEC" -cf - "journald@$NS.conf" | run "tar -xf - -C $dir"
  tar -C drill -cf - live-cap-host.sh | run "tar -xf - -C $dir"
  run "cd $dir && NS=$NS CAP_MB=$CAP_MB WRITE_MB=$WRITE_MB CONTAINER=$CONTAINER RPC=$RPC bash live-cap-host.sh $dir/journald@$NS.conf 2>&1; echo \"HOST_RC=\$?\""
  run "rm -rf $dir"
  echo "finished $(date -u +%FT%TZ)"
} 2>&1 | red | tee "$SEC/out"
HR="$(sed -n 's/^HOST_RC=//p' "$SEC/out" | tail -1)"
F="$(sed -n 's/^HOST_RESULT fails=//p' "$SEC/out" | tail -1)"
echo "RESULT fails=${F:-?} host_rc=${HR:-?}"
[ "${F:-x}" = 0 ] && [ "${HR:-x}" = 0 ]
