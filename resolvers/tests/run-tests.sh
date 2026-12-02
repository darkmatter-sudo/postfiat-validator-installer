#!/usr/bin/env bash
# Stubbed tests for pft-resolvers: no root, no network, no docker, no host file touched. Every host path lives under a
# scratch root (PFT_RS_ROOT) and every external command is a stub in a scratch bin dir that records its argv.
# Each verify check has a negative control that must FAIL that check with its specific reason.
# Usage: bash resolvers/tests/run-tests.sh      (TEST_TMPDIR, default $HOME/.cache: /tmp may be noexec)
# Stub bodies are single-quoted on purpose (they expand when the stub runs).
# shellcheck disable=SC2016,SC2015,SC2002
set -uo pipefail
umask 022
HERE="$(cd "$(dirname "$0")" && pwd)"
TOOL="$HERE/../pft-resolvers.sh"
BASE="${TEST_TMPDIR:-$HOME/.cache}"
mkdir -p "$BASE"
W="$(mktemp -d -p "$BASE" rs-tests.XXXXXX)" || exit 2
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; }
NEW="9.9.9.9 149.112.112.112 1.1.1.1 1.0.0.1"
CRES=/var/lib/docker/containers/c0ffee/resolv.conf

# ---------- stubs ----------
mkdir -p "$W/bin"
stub() { printf '#!/usr/bin/env bash\necho "%s $*" >> "$S/calls"\n%s\n' "$1" "$2" > "$W/bin/$1"; chmod 755 "$W/bin/$1"; }
stub resolvectl 'case "$1" in dns) cat "$S/resolvectl.dns" ;; status) cat "$S/resolvectl.status" ;; esac'
stub dig 'srv=""; name=""; for a in "$@"; do case "$a" in @*) srv="${a#@}" ;; +*|A) ;; *) name="$a" ;; esac; done
k="$S/dig/${CNS:+c_}${srv}_$name"
if [ -f "$k.flaky" ] && [ "$(cat "$k.flaky")" -gt 0 ]; then echo $(($(cat "$k.flaky") - 1)) > "$k.flaky"; st=TIMEOUT
elif [ -f "$k" ]; then read -r st fl < "$k"; elif [ "$name" = dnssec-failed.org ]; then st=SERVFAIL; fl="qr rd ra"
else st=NOERROR; fl="qr rd ra ad"; fi
[ "$st" = TIMEOUT ] && { echo ";; connection timed out; no servers could be reached"; exit 9; }
printf ";; ->>HEADER<<- opcode: QUERY, status: %s, id: 1\n;; flags: %s; QUERY: 1, ANSWER: 1\n" "$st" "$fl"'
stub nsenter 'while [ "$1" != -- ]; do shift; done; shift; CNS=1 exec "$@"'
stub getent 'n="$2"; if [ -f "$S/getent.ok/$n" ]; then echo "203.0.113.9 STREAM $n"; exit 0; fi
[ -f "$S/getent.fail/$n" ] || [ "$n" = dnssec-failed.org ] && exit 2; echo "203.0.113.7 STREAM $n"'
stub docker 'case "$*" in "inspect -f {{.State.Running}} "*) [ "${*: -1}" = "$(cat "$S/docker.name")" ] && echo true || exit 1 ;;
inspect\ -f*) cat "$S/docker.inspect" ;; *) exit 1 ;; esac'
stub iptables '[ "$1" = -S ] && [ -f "$S/ipt.$2" ] && cat "$S/ipt.$2" || exit 1'
stub pft-maint 'exit "$(cat "$S/maint.rc")"'
stub networkctl '[ -f "$S/fail.networkctl" ] && exit 1; exit 0'
stub systemctl '[ -f "$S/fail.systemctl" ] && exit 1
[ "$*" = "restart systemd-resolved" ] || exit 0
g=$(sed -n "s/^DNS=//p" "$PFT_RS_ROOT/etc/systemd/resolved.conf.d/90-pft-resolvers.conf" 2>/dev/null)
l="192.0.2.53 192.0.2.54"; [ -f "$PFT_RS_ROOT/etc/systemd/network/10-netplan-eth0.network.d/90-pft-resolvers.conf" ] && l=""
[ -f "$S/sticky.extra" ] && l="$l 192.0.2.99"
printf "Global: %s\nLink 2 (eth0): %s\nLink 3 (docker0):\n" "$g" "$l" > "$S/resolvectl.dns"
[ -f "$S/startedat.bump" ] && sed -i "s/|2026-11-27T07:25:34Z$/|2026-12-02T00:00:00Z/" "$S/docker.inspect"; exit 0'
stub pft-egress '[ -f "$S/fail.egress" ] && exit 1
f="$PFT_RS_ROOT/var/lib/pft-egress/$3.json"
{ echo "-N PFT-EGRESS"; for r in $(jq -r ".policy.resolvers[]" "$f"); do for p in udp tcp; do
echo "-A PFT-EGRESS -d $r/32 -p $p -m $p --dport 53 -m comment --comment \"pft-egress dns\" -j RETURN"; done; done
echo "-A PFT-EGRESS -p tcp -m multiport --dports 443,2559 -j RETURN"; echo "-A PFT-EGRESS -j DROP"; } > "$S/ipt.PFT-EGRESS"
jq --arg l "$(cat "$S/ipt.PFT-EGRESS")" ".live_rules = (\$l | split(\"\n\"))" "$f" > "$f.t" && mv "$f.t" "$f"'
stub pft-dnsaudit '[ "$1" = names ] && cat "$S/names"'

# ---------- fixtures ----------
setup() { # MODE = direct (sentry) | embedded (validator)
  S="$W/case$((++N))"; export S
  export PFT_RS_ROOT="$S/root" PFT_RS_TEST=1 PFT_RS_SETTLE=0 PFT_RS_CONF=/etc/pft-resolvers.env PFT_RS_DIG_PAUSE=0
  export PFT_RS_DIG="$W/bin/dig" PFT_RS_GETENT="$W/bin/getent" PFT_RS_RESOLVECTL="$W/bin/resolvectl" \
    PFT_RS_DOCKER="$W/bin/docker" PFT_RS_NSENTER="$W/bin/nsenter" PFT_RS_IPT="$W/bin/iptables" \
    PFT_RS_MAINT="$W/bin/pft-maint" PFT_RS_SYSTEMCTL="$W/bin/systemctl" PFT_RS_NETWORKCTL="$W/bin/networkctl" \
    PFT_RS_EGRESS="$W/bin/pft-egress" PFT_RS_DNSAUDIT="$W/bin/pft-dnsaudit"
  mkdir -p "$S/dig" "$S/getent.ok" "$S/getent.fail" "$PFT_RS_ROOT/etc/netplan" "$PFT_RS_ROOT/var/lib/pft-egress" \
    "$PFT_RS_ROOT$(dirname "$CRES")" "$PFT_RS_ROOT/etc/systemd/network"
  : > "$S/calls"; echo 0 > "$S/maint.rc"
  printf 'vl postfiat.org\npeer\tsentry.example\nntfy ntfy.sh\napt archive.ubuntu.com\n' | tr '\t' ' ' > "$S/names"
  printf 'Global:\nLink 2 (eth0): 192.0.2.53 192.0.2.54\nLink 3 (docker0):\n' > "$S/resolvectl.dns"
  printf 'Global\n       Protocols: -LLMNR -mDNS -DNSOverTLS DNSSEC=no/unsupported\nresolv.conf mode: stub\nLink 2 (eth0)\n' > "$S/resolvectl.status"
  printf 'network:\n  version: 2\n' > "$PFT_RS_ROOT/etc/netplan/50-cloud-init.yaml"
  if [ "${1:-direct}" = direct ]; then
    echo postfiatd-sentry > "$S/docker.name"
    printf '# Generated by Docker Engine.\n\nnameserver 192.0.2.53\nnameserver 192.0.2.54\nsearch .\n\n# Based on host file: %s (legacy)\n# Overrides: []\n' \
      "'/run/systemd/resolve/resolv.conf'" > "$PFT_RS_ROOT$CRES"
    printf '{"policy":{"resolvers":["192.0.2.53","192.0.2.54"],"network":"bridge"},"live_rules":[]}\n' \
      > "$PFT_RS_ROOT/var/lib/pft-egress/postfiatd-sentry.json"
    S="$S" PFT_RS_ROOT="$PFT_RS_ROOT" "$W/bin/pft-egress" reapply --container postfiatd-sentry
  else
    echo postfiatd > "$S/docker.name"
    printf '# Generated by Docker Engine.\n\nnameserver 127.0.0.11\nsearch .\noptions edns0 trust-ad ndots:0\n\n# Based on host file: %s (internal resolver)\n# ExtServers: [host(127.0.0.53)]\n# Overrides: []\n' \
      "'/etc/resolv.conf'" > "$PFT_RS_ROOT$CRES"
    printf -- '-N PFT-EGRESS\n-A PFT-EGRESS -p tcp -m multiport --dports 443,2559 -j RETURN\n-A PFT-EGRESS -j DROP\n' > "$S/ipt.PFT-EGRESS"
  fi
  echo "4242|$CRES|2026-11-27T07:25:34Z" > "$S/docker.inspect"
  : > "$S/calls"
}
N=0
tree() { (cd "$PFT_RS_ROOT" && find . -path ./var/lib/pft-resolvers -prune -o \( -type f -o -type d \) -print0 | sort -z |
  xargs -0 -I{} sh -c 'if [ -d "{}" ]; then echo "d {} $(stat -c %a "{}")"; else echo "f {} $(stat -c %a "{}") $(sha256sum < "{}")"; fi'); }
run() { OUT="$("$TOOL" "$@" 2>&1)"; RC=$?; }
has() { grep -qF -- "$1" <<<"$OUT"; }
expect_rc() { [ "$RC" = "$1" ] || { bad "$2" "rc=$RC (want $1): $(tail -3 <<<"$OUT" | tr '\n' '|')"; return 1; }; }
check_line() { # NAME STATUS CHECK REASON-SUBSTRING : verify output has "[STATUS] CHECK ... REASON"
  if grep -E "^\[$2\] $3 " <<<"$OUT" | grep -qF -- "$4"; then ok "$1"
  else bad "$1" "no '[$2] $3 ... $4' line: $(grep -E "\] $3 " <<<"$OUT" | head -1)"; fi
}
applied() { setup "$1"; run apply --yes; }

# ---------- plan ----------
setup direct; T0="$(tree)"; run plan
expect_rc 0 "plan exit 0" && has "not the configured set" && has "mode=direct" && has "DNS=$NEW" && ok "plan: shows current state and rendered files"
[ "$(tree)" = "$T0" ] && ! grep -qvE '^(resolvectl|docker inspect|iptables -S)' "$S/calls" && ok "plan: read-only (tree unchanged, only read calls)" \
  || bad "plan: read-only" "$(cat "$S/calls")"

# ---------- refusals ----------
setup direct; T0="$(tree)"; run apply
expect_rc 4 "apply without --yes refused" && has "add --yes" && ok "apply without --yes: REFUSED exit 4"
echo 1 > "$S/maint.rc"; run apply --yes
expect_rc 4 "apply outside window" && has "no active pft-maint window" && [ "$(tree)" = "$T0" ] && ok "apply outside a pft-maint window: REFUSED exit 4, nothing written"
run rollback --yes; expect_rc 4 "rollback outside window" && ok "rollback outside a pft-maint window: REFUSED exit 4"
echo 0 > "$S/maint.rc"; run rollback --yes; expect_rc 2 "rollback without backup" && has "nothing to restore" && ok "rollback without a backup: exit 2, nothing done"
setup direct; rm "$PFT_RS_ROOT/var/lib/pft-egress/postfiatd-sentry.json"; run apply --yes
expect_rc 4 "egress chain without state" && has "does not" && ok "apply refuses when the egress chain has no pft-egress state"
setup direct; printf 'nameserver 127.0.0.11\n' > "$PFT_RS_ROOT$CRES"; T0="$(tree)"; run apply --yes
expect_rc 4 "unknown container mode" && has "not supported" && [ "$(tree)" = "$T0" ] && ok "apply refuses an embedded resolver without ExtServers host(127.0.0.53)"
setup direct; : > "$S/docker.name"; run apply --yes
expect_rc 4 "no container" && has "container not found" && ok "apply refuses without a running node container"

# ---------- sentry (direct) cycle ----------
setup direct; T0="$(tree)"; INO0="$(stat -c %i "$PFT_RS_ROOT$CRES")"; run apply --yes
if expect_rc 0 "sentry apply"; then ok "sentry apply: exit 0 (RESULT: PASS)"; else echo "$OUT"; fi
has "apply RESULT: PASS" && has "StartedAt unchanged" && ok "sentry apply: RESULT line names unchanged StartedAt"
[ "$(sed -n 's/^DNS=//p' "$PFT_RS_ROOT/etc/systemd/resolved.conf.d/90-pft-resolvers.conf")" = "$NEW" ] \
  && grep -qx 'FallbackDNS=' "$PFT_RS_ROOT/etc/systemd/resolved.conf.d/90-pft-resolvers.conf" \
  && grep -qx 'DNS=' "$PFT_RS_ROOT/etc/systemd/network/10-netplan-eth0.network.d/90-pft-resolvers.conf" && ok "sentry apply: both drop-ins written"
[ "$(stat -c %i "$PFT_RS_ROOT$CRES")" = "$INO0" ] && [ "$(awk '$1=="nameserver"{printf "%s ",$2}' "$PFT_RS_ROOT$CRES")" = "$NEW " ] \
  && grep -q '^# Overrides' "$PFT_RS_ROOT$CRES" && ok "sentry apply: container resolv.conf rewritten in place (same inode, other lines kept)"
[ "$(jq -r '.policy.resolvers|join(" ")' "$PFT_RS_ROOT/var/lib/pft-egress/postfiatd-sentry.json")" = "$NEW" ] \
  && grep -q 'pft-egress reapply --container postfiatd-sentry' "$S/calls" && ok "sentry apply: egress allowlist moved via pft-egress reapply"
grep -E '^docker ' "$S/calls" | grep -qv '^docker inspect -f' && bad "apply: only docker inspect" "$(grep '^docker' "$S/calls")" || ok "sentry apply: docker used for inspect only (no exec/restart/stop)"
grep -q '^networkctl reload' "$S/calls" && grep -q '^systemctl restart systemd-resolved' "$S/calls" && ok "sentry apply: networkctl reload + restart systemd-resolved"
run verify; expect_rc 0 "verify new after apply" && check_line "verify after apply: resolvers PASS" PASS resolvers "exactly the 4" \
  && check_line "verify after apply: egress PASS" PASS egress "only to the configured" && check_line "verify after apply: container PASS" PASS container "exactly the configured"
run apply --yes; expect_rc 0 "apply twice" && has "no change" && ok "apply twice: no change"
run rollback --yes
if expect_rc 0 "sentry rollback"; then ok "sentry rollback: exit 0"; else echo "$OUT"; fi
[ "$(tree)" = "$T0" ] && ok "sentry rollback: every file and directory byte-identical to before apply (drop-in dirs removed)" || bad "rollback tree" "$(diff <(echo "$T0") <(tree))"
[ "$(stat -c %i "$PFT_RS_ROOT$CRES")" = "$INO0" ] && ok "sentry rollback: container resolv.conf restored in place (same inode)"
has "rollback RESULT: PASS" && check_line "rollback: old-state resolvers PASS" PASS resolvers "pre-apply resolvers are back"
grep -E '^\[PASS\] restored:' <<<"$OUT" | grep -q 'resolv.conf' && ok "rollback: verify --expect old checks the container resolv.conf"
[ "$(grep -c 'pft-egress reapply' "$S/calls")" = 2 ] && ok "sentry rollback: egress restored via a second pft-egress reapply"
ls -d "$PFT_RS_ROOT"/var/lib/pft-resolvers/rolled-back-* >/dev/null 2>&1 && [ ! -e "$PFT_RS_ROOT/var/lib/pft-resolvers/backup" ] && ok "rollback: backup archived, re-apply possible"
run apply --yes; expect_rc 0 "sentry re-apply" && has "apply RESULT: PASS" && ok "sentry re-apply after rollback: PASS"

# ---------- validator (embedded) ----------
setup embedded; C0="$(sha256sum < "$PFT_RS_ROOT$CRES")"; run apply --yes
if expect_rc 0 "validator apply"; then ok "validator apply: exit 0"; else echo "$OUT"; fi
[ "$(sha256sum < "$PFT_RS_ROOT$CRES")" = "$C0" ] && ! grep -q pft-egress "$S/calls" && ok "validator apply: container resolv.conf and egress untouched"
run verify; check_line "validator verify: container PASS (embedded)" PASS container "embedded DNS" ; check_line "validator verify: egress PASS (no DNS rule)" PASS egress "permits no DNS"

# ---------- auto-rollback ----------
setup direct; T0="$(tree)"; echo "NOERROR qr rd ra" > "$S/dig/1.1.1.1_dnssec-failed.org"; run apply --yes
expect_rc 1 "apply auto-rollback" && has "verify FAILED - rolling back" && has "rollback RESULT: PASS" && [ "$(tree)" = "$T0" ] \
  && ok "apply: verify FAIL -> automatic rollback, tree byte-identical"
setup direct; T0="$(tree)"; touch "$S/startedat.bump"; run apply --yes
expect_rc 1 "startedat change" && has "StartedAt changed" && [ "$(tree)" = "$T0" ] && ok "apply: container StartedAt change -> rollback"
setup direct; T0="$(tree)"; touch "$S/fail.egress"; run apply --yes
expect_rc 1 "egress reapply fail" && has "pft-egress reapply failed" && ok "apply: pft-egress reapply failure -> rollback"
setup direct; T0="$(tree)"; touch "$S/fail.networkctl"; run apply --yes
expect_rc 1 "networkctl fail" && has "networkctl reload failed" && ok "apply: networkctl failure -> rollback"
setup direct; T0="$(tree)"; touch "$S/sticky.extra"; run apply --yes
expect_rc 1 "sticky provider resolver" && check_line "apply: provider resolver still listed -> [FAIL] resolvers, rolled back" FAIL resolvers "1 unexpected" && [ "$(tree)" = "$T0" ] && ok "apply: sticky resolver rollback byte-identical"
setup direct; run apply --yes; echo "x" >> "$PFT_RS_ROOT/etc/systemd/resolved.conf.d/90-pft-resolvers.conf"; run apply --yes
expect_rc 4 "stale backup" && has "run rollback first" && ok "apply refuses over an earlier backup when verify fails"

# ---------- negative controls: each must FAIL its own check ----------
nc() { # NAME CHECK REASON MUTATION...
  local name="$1" chk="$2" why="$3"; shift 3
  applied direct; "$@"; run verify
  [ "$RC" = 1 ] || { bad "control $name: verify exit $RC (want 1)"; return; }
  check_line "control $name -> [FAIL] $chk" FAIL "$chk" "$why"
}
m_files() { echo "DNSSEC=yes" >> "$PFT_RS_ROOT/etc/systemd/network/10-netplan-eth0.network.d/90-pft-resolvers.conf"; }
m_extra() { printf 'Global: %s\nLink 2 (eth0): 192.0.2.53\n' "$NEW" > "$S/resolvectl.dns"; }
m_missing() { printf 'Global: 9.9.9.9 1.1.1.1 1.0.0.1\nLink 2 (eth0):\n' > "$S/resolvectl.dns"; }
m_fallback() { printf 'Global\nFallback DNS Servers: 8.8.8.8\n' >> "$S/resolvectl.status"; }
m_noad() { echo "NOERROR qr rd ra" > "$S/dig/149.112.112.112_ietf.org"; }
m_bogus() { echo "NOERROR qr rd ra" > "$S/dig/1.0.0.1_dnssec-failed.org"; }
m_stubgood() { touch "$S/getent.fail/ietf.org"; }
m_stubbogus() { touch "$S/getent.ok/dnssec-failed.org"; }
m_name() { touch "$S/getent.fail/ntfy.sh"; }
m_nonames() { : > "$S/names"; }
m_cnew() { sed -i 's/^nameserver 1\.0\.0\.1$/nameserver 192.0.2.53/' "$PFT_RS_ROOT$CRES"; }
m_cgood() { echo "SERVFAIL qr rd ra" > "$S/dig/c_9.9.9.9_ietf.org"; }
m_ctimeout() { for r in $NEW; do echo "TIMEOUT -" > "$S/dig/c_${r}_ietf.org"; done; }
m_cbogus() { echo "NOERROR qr rd ra" > "$S/dig/c_9.9.9.9_dnssec-failed.org"; }
m_egress() { echo '-A PFT-EGRESS -d 192.0.2.53/32 -p udp -m udp --dport 53 -j RETURN' >> "$S/ipt.PFT-EGRESS"; }
m_nochain() { rm "$S/ipt.PFT-EGRESS"; }
nc files files "missing or differs" m_files
nc extra-resolver resolvers "1 unexpected and 0 missing" m_extra
nc missing-resolver resolvers "0 unexpected and 1 missing" m_missing
nc fallback fallback "fallback DNS servers configured" m_fallback
nc no-ad ad:2 "expected NOERROR with ad" m_noad
nc bogus-accepted bogus:4 "expected SERVFAIL" m_bogus
nc stub-good stub:good "cannot resolve ietf.org" m_stubgood
nc stub-bogus stub:bogus "returned an address for dnssec-failed.org" m_stubbogus
nc required-name name:ntfy.sh "no address" m_name
nc no-names names "both empty" m_nonames
nc container-ns container "not the configured resolvers" m_cnew
nc cpath-good cpath:good "ietf.org SERVFAIL" m_cgood
nc cpath-timeout cpath:good "ietf.org TIMEOUT" m_ctimeout
nc cpath-bogus cpath:bogus "expected SERVFAIL" m_cbogus
nc egress-extra egress "not exactly the expected set" m_egress
nc egress-absent egress "not present" m_nochain
# dig retries: only a TIMEOUT is re-sent (DIG_ATTEMPTS=3); an answer, right or wrong, is final
digc() { grep -c "^dig .* +dnssec @$1 $2 A$" "$S/calls"; }   # host-path resolver probes only (the container path sends no +dnssec)
applied direct; echo 1 > "$S/dig/9.9.9.9_ietf.org.flaky"; echo 2 > "$S/dig/9.9.9.9_dnssec-failed.org.flaky"; : > "$S/calls"; run verify
expect_rc 0 "transient timeouts: verify exit 0" && check_line "transient timeout (1x) -> [PASS] ad:1 on try 2" PASS ad:1 "AD on ietf.org (try 2 of 3)"
check_line "transient timeout (2x) -> [PASS] bogus:1 on try 3" PASS bogus:1 "SERVFAIL for dnssec-failed.org (try 3 of 3)"
[ "$(digc 9.9.9.9 ietf.org)" = 2 ] && [ "$(digc 9.9.9.9 dnssec-failed.org)" = 3 ] && ok "transient timeouts: 2 and 3 queries sent" \
  || bad "transient timeouts: queries sent $(digc 9.9.9.9 ietf.org)/$(digc 9.9.9.9 dnssec-failed.org) (want 2/3)"
applied direct; echo "TIMEOUT -" > "$S/dig/149.112.112.112_ietf.org"; : > "$S/calls"; run verify; expect_rc 1 "persistent timeout: verify exit 1"
check_line "control persistent timeout -> [FAIL] ad:2 after 3 tries" FAIL ad:2 "ietf.org TIMEOUT flags=- (expected NOERROR with ad) (try 3 of 3)"
[ "$(digc 149.112.112.112 ietf.org)" = 3 ] && ok "persistent timeout: exactly 3 queries" || bad "persistent timeout: $(digc 149.112.112.112 ietf.org) queries (want 3)"
applied direct; m_noad; m_bogus; : > "$S/calls"; run verify
[ "$(digc 149.112.112.112 ietf.org)" = 1 ] && [ "$(digc 1.0.0.1 dnssec-failed.org)" = 1 ] && check_line "wrong answers are not retried (1 query each)" FAIL bogus:4 "NOERROR for dnssec-failed.org (expected SERVFAIL)" \
  || bad "wrong answers retried: $(digc 149.112.112.112 ietf.org)/$(digc 1.0.0.1 dnssec-failed.org) queries (want 1/1)"
setup embedded; run apply --yes; m_egress; run verify; check_line "control embedded-egress-dns -> [FAIL] egress" FAIL egress "not exactly the expected set"
setup embedded; run apply --yes; sed -i 's/host(127.0.0.53)/192.0.2.53/' "$PFT_RS_ROOT$CRES"; run verify
check_line "control embedded-without-host-stub -> [FAIL] container" FAIL container "not understood"
# rollback old-state: a separate verify --expect old after the rollback uses the archived backup; drift must FAIL restored:
applied direct; run rollback --yes; d="$(ls -d "$PFT_RS_ROOT"/var/lib/pft-resolvers/rolled-back-*)"
run verify --expect old; expect_rc 0 "verify old after rollback" && has "[INFO] backup" && has "${d#"$PFT_RS_ROOT"}" \
  && ok "verify --expect old after rollback: PASS against the archived rolled-back-* backup"
echo "# drift" >> "$PFT_RS_ROOT$CRES"; run verify --expect old
check_line "control old-state drift -> [FAIL] restored:" FAIL "restored:$CRES" "differs from the pre-apply copy"
setup direct; run verify --expect old; expect_rc 1 "verify old without backup" && has "no backup manifest" \
  && ok "control verify --expect old without any backup -> FAIL (no manifest)"

echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
