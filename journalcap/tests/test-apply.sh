#!/usr/bin/env bash
# Offline tests for pft-journalcap plan/apply/rollback/confhash/archive/restore/metrics/pull validation, in a fake
# root (PFT_JC_ROOT) with stub systemctl, ufw and journalctl that log their calls. No root, no journald changes.
# Every behaviour has a red control (a case that must fail, with its reason asserted).
# Usage: bash journalcap/tests/test-apply.sh     (TMPDIR must be exec-able: run-tests.sh sets $HOME/.cache)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
SRC="$PWD"
T="$(mktemp -d -p "${TMPDIR:-$HOME/.cache}" jc-apply.XXXXXX)"
trap 'rm -rf "$T"' EXIT
FAILS=0; N=0
ok() { N=$((N + 1)); echo "ok   $1"; }
bad() { N=$((N + 1)); FAILS=$((FAILS + 1)); echo "FAIL $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkdir -p "$T/stub"
cat > "$T/stub/systemctl" <<'EOS'
#!/usr/bin/env bash
echo "systemctl $*" >> "$JC_CALLS"
case "$1" in is-active) exit 1 ;; esac
exit 0
EOS
cat > "$T/stub/ufw" <<'EOS'
#!/usr/bin/env bash
echo "ufw $*" >> "$JC_CALLS"
st="$JC_UFW_STATE"
case "$1" in
  status) [ -f "$st" ] && cat "$st"; exit 0 ;;
  allow) [ "$(id -u)" -ne 0 ] || exit 9; printf '%s/tcp                  ALLOW       %s              # pft-journalcap\n' "${9}" "${5}" > "$st" ;;
  delete) rm -f "$st" ;;
esac
exit 0
EOS
cat > "$T/stub/journalctl" <<'EOS'
#!/usr/bin/env bash
# archive stub: logs the call, prints a small export stream (JC_EXPORT) and writes the cursor file it was given
echo "journalctl $*" >> "$JC_CALLS"
[ -n "${JC_JOURNALCTL_FAIL:-}" ] && exit 1
for a in "$@"; do case "$a" in --cursor-file=*) echo "s=stub;i=$RANDOM" > "${a#--cursor-file=}" ;; esac; done
for a in "$@"; do case "$a" in -o) [ -f "${JC_EXPORT:-/nonexistent}" ] && cat "$JC_EXPORT" ;; esac; done
exit 0
EOS
chmod 755 "$T/stub/"*

mkroot() { # fresh fake host: logship applied (conf, keys), bridge drop-in dir with an unrelated drop-in
  local r="$1"
  rm -rf "$r"; mkdir -p "$r/etc/pft-logship/tls" "$r/etc/systemd/system/pft-logship-dockerlog@.service.d" \
    "$r/etc/systemd/journald.conf.d" "$r/var/lib/pft-exporter/textfile" "$r/usr/local/sbin" "$r/var/log/journal"
  echo 0123456789abcdef0123456789abcdef > "$r/etc/machine-id"
  printf '# logship conf\nSELF_NAME=a-host\nPEER_NAME=b-host\nSELF_ADDR=198.51.100.9\nPEER_ADDR=192.0.2.7\nDOCKER_CONTAINERS=nodec\n' > "$r/etc/pft-logship.env"
  chmod 600 "$r/etc/pft-logship.env"
  for f in host.key host.crt ca.crt; do echo "$f" > "$r/etc/pft-logship/tls/$f"; done
  printf '[Service]\nNoNewPrivileges=yes\n' > "$r/etc/systemd/system/pft-logship-dockerlog@.service.d/50-unitguard.conf"
  printf '[Journal]\nSeal=yes\n' > "$r/etc/systemd/journald.conf.d/pft-audittrail.conf"
  printf '#!/bin/sh\necho old logship\n' > "$r/usr/local/sbin/pft-logship"; chmod 755 "$r/usr/local/sbin/pft-logship"
  printf 'HOST=%s\n' "${2:-sentry}" > "$r/etc/pft-journalcap.env"
}
export JC_CALLS="$T/calls" JC_UFW_STATE="$T/ufw.state"
jc() { # ROOT ARGS... -> runs the wrapper in the fake root, output in $T/out, rc returned
  local r="$1"; shift
  PFT_JC_TEST=1 PFT_JC_ROOT="$r" PFT_JC_SYSTEMCTL="$T/stub/systemctl" PFT_JC_UFW="$T/stub/ufw" \
    PFT_JC_JOURNALCTL="$T/stub/journalctl" bash "$SRC/pft-journalcap.sh" "$@" > "$T/out" 2>&1
}
R1="$T/root1"

# ---------------------------------------------------------------- apply / re-apply / rollback round trip
mkroot "$R1" sentry; : > "$JC_CALLS"; rm -f "$JC_UFW_STATE"
jc "$R1" confhash; cp "$T/out" "$T/h0"
check "confhash before apply lists every managed path as the fake host has it" \
  "grep -c . '$T/h0' | grep -qx 17 && grep -q 'ABSENT .*pft-journalcap-archive.timer' '$T/h0' && grep -q 'ufw-rule-absent' '$T/h0'"

: > "$JC_CALLS"
jc "$R1" apply --dry-run; rc=$?; cp "$JC_CALLS" "$T/calls-dry"; cp "$T/out" "$T/dry1"
jc "$R1" confhash; cp "$T/out" "$T/hd"
check "apply --dry-run exits 0 and changes nothing (confhash identical, no state dir)" \
  "[ $rc -eq 0 ] && cmp -s '$T/h0' '$T/hd' && [ ! -e '$R1/var/lib/pft-journalcap' ]"
check "apply --dry-run prints the logship conf body with both host addresses masked" \
  "grep -q 'SELF_ADDR=<self>' '$T/dry1' && grep -q 'PEER_ADDR=<peer>' '$T/dry1' && ! grep -Eq '192[.]0[.]2[.]7|198[.]51[.]100[.]9' '$T/dry1'"
check "apply --dry-run calls no stub (systemctl/ufw only printed)" "[ ! -s '$T/calls-dry' ]"

: > "$JC_CALLS"
jc "$R1" apply; rc=$?; cp "$T/out" "$T/apply1"
check "apply exits 0" "[ $rc -eq 0 ]"
check "apply writes the node namespace conf with its own cap, unsealed" \
  "grep -qx 'SystemMaxUse=3G' '$R1/etc/systemd/journald@pftnode.conf' && grep -qx 'Seal=no' '$R1/etc/systemd/journald@pftnode.conf'"
check "apply writes an explicit system journal cap" "grep -qx 'SystemMaxUse=2500M' '$R1/etc/systemd/journald.conf.d/pft-journalcap.conf'"
check "apply moves the bridge into the namespace (LogNamespace drop-in), unrelated drop-in untouched" \
  "grep -qx 'LogNamespace=pftnode' '$R1/etc/systemd/system/pft-logship-dockerlog@.service.d/pft-journalcap.conf' && grep -qx 'NoNewPrivileges=yes' '$R1/etc/systemd/system/pft-logship-dockerlog@.service.d/50-unitguard.conf'"
check "apply sets DOCKER_NAMESPACE once in the logship conf and keeps every other line" \
  "[ \$(grep -c '^DOCKER_NAMESPACE=pftnode$' '$R1/etc/pft-logship.env') -eq 1 ] && grep -q '^PEER_ADDR=192.0.2.7$' '$R1/etc/pft-logship.env' && [ \$(stat -c %a '$R1/etc/pft-logship.env') = 600 ]"
check "apply installs the updated pft-logship (DOCKER_NAMESPACE aware)" "grep -q DOCKER_NAMESPACE '$R1/usr/local/sbin/pft-logship'"
check "upload unit reads the namespace directory and targets the peer on the node port" \
  "grep -q -- '--directory=/var/log/journal/0123456789abcdef0123456789abcdef.pftnode --url=https://192.0.2.7:19533' '$R1/etc/systemd/system/pft-journalcap-upload-node.service'"
check "receiver socket listens on 19533, receiver stores into remote-pftnode, vacuum caps it at 3G" \
  "grep -qx 'ListenStream=19533' '$R1/etc/systemd/system/pft-journalcap-remote-node.socket' && grep -q -- '--output=/var/log/journal/remote-pftnode/' '$R1/etc/systemd/system/pft-journalcap-remote-node.service' && grep -q -- '--vacuum-size=3G' '$R1/etc/systemd/system/pft-journalcap-vacuum-node.service'"
check "upload + receiver units hide pft-logship's journal-upload/-remote conf (else: 'cannot use more than one --url' / 'Key file specified twice')" \
  "(for u in upload:pft-journalcap-upload-node remote:pft-journalcap-remote-node; do f='$R1/etc/systemd/system/'\${u#*:}.service; k=\${u%%:*}; grep -qx \"TemporaryFileSystem=/etc/systemd/journal-\$k.conf.d:ro\" \"\$f\" && grep -qx \"BindReadOnlyPaths=/dev/null:/etc/systemd/journal-\$k.conf\" \"\$f\" || exit 1; done)"
check "vacuum unit skips (condition) instead of failing while the peer node store does not exist yet" \
  "grep -qx 'ConditionPathIsDirectory=/var/log/journal/remote-pftnode' '$R1/etc/systemd/system/pft-journalcap-vacuum-node.service'"
check "apply restarts journald and the bridge, and never names a postfiatd unit or docker" \
  "grep -qx 'systemctl restart systemd-journald.service' '$JC_CALLS' && grep -qx 'systemctl restart pft-logship-dockerlog@nodec.service' '$JC_CALLS' && ! grep -Eq '(^| )docker( |$)|postfiatd' '$JC_CALLS'"
check "apply adds exactly one UFW rule, peer address only" \
  "[ \$(grep -c '^ufw allow' '$JC_CALLS') -eq 1 ] && grep -qx 'ufw allow proto tcp from 192.0.2.7 to any port 19533 comment pft-journalcap' '$JC_CALLS'"
check "apply seeds the security archive (export, no --since) BEFORE it restarts journald and vacuums" \
  "e=\$(grep -n -- ' -o export ' '$JC_CALLS' | head -1 | cut -d: -f1); j=\$(grep -nx 'systemctl restart systemd-journald.service' '$JC_CALLS' | head -1 | cut -d: -f1); v=\$(grep -n -- '--vacuum-size=2500M' '$JC_CALLS' | head -1 | cut -d: -f1); [ -n \"\$e\" ] && [ -n \"\$j\" ] && [ -n \"\$v\" ] && [ \"\$e\" -lt \"\$j\" ] && [ \"\$e\" -lt \"\$v\" ] && ! grep -q -- '--since=' '$JC_CALLS' && [ -s '$R1/var/lib/pft-journalcap/archive/local/.cursor' ] && grep -q 'seed the security archive' '$T/apply1'"
check "apply output masks the peer address" "! grep -q 192.0.2.7 '$T/apply1' && grep -q '<peer>' '$T/apply1'"
check "sentry apply has no pull units (validator only)" "[ ! -e '$R1/etc/systemd/system/pft-journalcap-pull@.service' ]"
jc "$R1" confhash; cp "$T/out" "$T/h1"
check "confhash after apply differs from before" "! cmp -s '$T/h0' '$T/h1' && grep -q 'ufw-rule-present' '$T/h1'"

: > "$JC_CALLS"
jc "$R1" apply; rc=$?
jc "$R1" confhash; cp "$T/out" "$T/h2"
check "second apply is a no-op: exit 0, 'already applied', confhash identical" \
  "[ $rc -eq 0 ] && jc '$R1' apply && grep -q 'already applied: nothing changed' '$T/out' && cmp -s '$T/h1' '$T/h2'"
check "second apply restarts nothing, adds no UFW rule and does not seed the archive again" \
  "! grep -Eq 'restart|daemon-reload|^ufw allow| -o export ' '$JC_CALLS'"
check "manifest records each path once (re-apply adds no line)" \
  "[ \$(awk '{print \$2}' '$R1/var/lib/pft-journalcap/manifest' | sort | uniq -d | wc -l) -eq 0 ]"

# an older upload unit (as installed by 688db1b, before the conf masking) -> apply rewrites it and restarts only the
# upload + receiver services; journald, the bridges and postfiatd are left alone
sed -i '/^TemporaryFileSystem=/d' "$R1/etc/systemd/system/pft-journalcap-upload-node.service"
: > "$JC_CALLS"
jc "$R1" apply; rc=$?; jc "$R1" confhash; cp "$T/out" "$T/h3"
check "apply over a changed unit body: exit 0, try-restarts upload + receiver only, confhash back to the applied state" \
  "[ $rc -eq 0 ] && grep -qx 'systemctl try-restart pft-journalcap-upload-node.service pft-journalcap-remote-node.service' '$JC_CALLS' && ! grep -Eq '(^| )restart ' '$JC_CALLS' && cmp -s '$T/h1' '$T/h3' && [ \$(awk '{print \$2}' '$R1/var/lib/pft-journalcap/manifest' | sort | uniq -d | wc -l) -eq 0 ]"

: > "$JC_CALLS"
jc "$R1" rollback; rc=$?; cp "$T/out" "$T/rb1"
jc "$R1" confhash; cp "$T/out" "$T/h3"
check "rollback exits 0 and restores confhash byte-identically (incl. UFW rule state)" \
  "[ $rc -eq 0 ] && cmp -s '$T/h0' '$T/h3'"
check "rollback removes the state dir (backups + manifest) and keeps the archive dir" \
  "[ ! -e '$R1/var/lib/pft-journalcap/manifest' ] && [ ! -e '$R1/var/lib/pft-journalcap/backup' ] && [ -d '$R1/var/lib/pft-journalcap/archive' ]"
check "rollback deletes the UFW rule and restarts journald + bridge" \
  "grep -qx 'ufw delete allow proto tcp from 192.0.2.7 to any port 19533 comment pft-journalcap' '$JC_CALLS' && grep -qx 'systemctl restart systemd-journald.service' '$JC_CALLS' && grep -qx 'systemctl restart pft-logship-dockerlog@nodec.service' '$JC_CALLS'"
check "rollback with nothing applied is a no-op" "jc '$R1' rollback && grep -q 'nothing to roll back' '$T/out'"

jc "$R1" apply && jc "$R1" confhash; cp "$T/out" "$T/h4"
check "re-apply after rollback gives the same confhash as the first apply" "cmp -s '$T/h1' '$T/h4'"

# red control: a tampered backup must make rollback fail loudly, not silently restore something else
echo tampered >> "$R1/var/lib/pft-journalcap/backup/%etc%pft-logship.env"
jc "$R1" rollback; rc=$?
check "red: rollback with a tampered backup exits 1 and names the file" \
  "[ $rc -eq 1 ] && grep -q 'FAIL restored /etc/pft-logship.env does not match its backup hash' '$T/out'"
check "red: a failed rollback keeps the manifest (so it can be retried)" "[ -f '$R1/var/lib/pft-journalcap/manifest' ]"
# live hosts run with an empty path prefix (R=""): the state cleanup must not depend on R being set
mkdir -p "$T/live/backup"; : > "$T/live/manifest"
check "rollback state cleanup works with an empty path prefix (live host, R=\"\")" \
  "bash -c 'set -u; R=\"\"; . \"\$1/journalcap_apply.sh\"; BACKUP_DIR=\"\$2/backup\"; MANIFEST=\"\$2/manifest\"; drop_state' _ '$SRC' '$T/live' && [ ! -e '$T/live/backup' ] && [ ! -e '$T/live/manifest' ]"
check "no :? guard on the path prefix R in the programs (R is empty on a live host)" "! grep -nF '\${R:?}' '$SRC'/journalcap_*.sh '$SRC/pft-journalcap.sh'"

# ---------------------------------------------------------------- validator role + configuration errors
R2="$T/root2"; mkroot "$R2" validator; rm -f "$JC_UFW_STATE"
jc "$R2" apply; rc=$?
check "validator apply adds the pull@ units and enables pull@sentry.timer" \
  "[ $rc -eq 0 ] && [ -f '$R2/etc/systemd/system/pft-journalcap-pull@.timer' ] && grep -q 'pft-journalcap-pull@sentry.timer' '$T/out'"
jc "$R2" rollback; rm -f "$JC_UFW_STATE"

R3="$T/root3"; mkroot "$R3" sentry; sed -i '/^PEER_ADDR=/d' "$R3/etc/pft-logship.env"
jc "$R3" apply; rc=$?
check "red: apply without PEER_ADDR exits 3 and writes nothing" \
  "[ $rc -eq 3 ] && grep -q 'PEER_ADDR not set' '$T/out' && [ ! -e '$R3/var/lib/pft-journalcap' ]"
mkroot "$R3" sentry; echo NODE_PORT=19532 >> "$R3/etc/pft-journalcap.env"
jc "$R3" apply; rc=$?
check "red: NODE_PORT = pft-logship's port is refused (exit 3)" "[ $rc -eq 3 ] && grep -q 'bad NODE_PORT' '$T/out'"
mkroot "$R3" sentry; echo HOST=bogus >> "$R3/etc/pft-journalcap.env"
jc "$R3" apply; rc=$?
check "red: HOST other than validator/sentry is refused (exit 3)" "[ $rc -eq 3 ] && grep -q 'HOST must be' '$T/out'"
mkroot "$R3" sentry; rm "$R3/etc/pft-logship/tls/ca.crt"
jc "$R3" apply; rc=$?
check "red: missing pft-logship TLS file is refused (exit 3)" "[ $rc -eq 3 ] && grep -q 'ca.crt missing' '$T/out'"
mkroot "$R3" sentry; echo SYSTEM_MAX_USE=lots >> "$R3/etc/pft-journalcap.env"
jc "$R3" apply; rc=$?
check "red: malformed size is refused (exit 3)" "[ $rc -eq 3 ] && grep -q 'bad SYSTEM_MAX_USE' '$T/out'"

# ---------------------------------------------------------------- archive (stub journalctl, real zstd)
R4="$T/root4"; mkroot "$R4" sentry; mkdir -p "$R4/var/log/journal/remote"
printf '__CURSOR=s=1\n__REALTIME_TIMESTAMP=1766300000000000\nMESSAGE=hello\n_TRANSPORT=audit\n\n' > "$T/export"
export JC_EXPORT="$T/export"
NOW=1766325600   # 2025-12-21T14:00:00Z, the start of an hour
: > "$JC_CALLS"
PFT_JC_NOW=$((NOW + 300)) jc "$R4" archive; rc=$?
A="$R4/var/lib/pft-journalcap/archive"
check "archive exits 0 and writes one part per source named by the hour end" \
  "[ $rc -eq 0 ] && [ -f '$A/local/20251221T140000Z.export.zst' ] && [ -f '$A/peer/20251221T140000Z.export.zst' ]"
check "a part decompresses to exactly the exported stream" "zstd -q -dc '$A/local/20251221T140000Z.export.zst' | cmp -s - '$T/export'"
check "first run (no cursor) seeds with the whole journal up to the hour start; the export filter is the security subset" \
  "grep -q -- ' --until=@$NOW --cursor-file=' '$JC_CALLS' && ! grep -q -- '--since=' '$JC_CALLS' && grep -q 'no cursor yet: seeding' '$T/out' && grep -q '_TRANSPORT=audit _TRANSPORT=kernel + SYSLOG_IDENTIFIER=sshd SYSLOG_IDENTIFIER=sudo SYSLOG_IDENTIFIER=su SYSLOG_IDENTIFIER=systemd-logind' '$JC_CALLS'"
check "the peer source reads the received journal of the peer" "grep -q -- '--directory=$R4/var/log/journal/remote' '$JC_CALLS'"
check "SHA256SUMS lists the part with its hash" "(cd '$A/local' && sha256sum -c --quiet SHA256SUMS)"
: > "$JC_CALLS"
PFT_JC_NOW=$((NOW + 600)) jc "$R4" archive
check "same hour again: no second export, part kept" "grep -q 'part for 2025-12-21T14:00:00Z exists' '$T/out' && ! grep -q -- '-o export' '$JC_CALLS'"
: > "$JC_CALLS"
PFT_JC_NOW=$((NOW + 3900)) jc "$R4" archive
check "next hour continues from the saved cursor (no --since)" \
  "[ -f '$A/local/20251221T150000Z.export.zst' ] && ! grep -q -- '--since=' '$JC_CALLS'"
JC_JOURNALCTL_FAIL=1 PFT_JC_NOW=$((NOW + 7500)) jc "$R4" archive; rc=$?
check "red: a failed export exits 1, says FAIL and leaves no part or temp file" \
  "[ $rc -eq 1 ] && grep -q 'FAIL local: export rc=1' '$T/out' && [ ! -e '$A/local/20251221T160000Z.export.zst' ] && ! ls '$A/local/'*.tmp >/dev/null 2>&1"
touch -d '40 days ago' "$A/local/20251221T140000Z.export.zst"
PFT_JC_NOW=$((NOW + 7500)) jc "$R4" archive
check "parts older than KEEP_DAYS_LOCAL (35) are pruned, newer ones kept" \
  "[ ! -e '$A/local/20251221T140000Z.export.zst' ] && [ -f '$A/local/20251221T150000Z.export.zst' ] && grep -q 'local: pruned 1 part' '$T/out'"
head -c 150000 /dev/urandom > "$T/big"; printf '__CURSOR=x\nMESSAGE=' > "$T/export"; base64 -w0 "$T/big" >> "$T/export"; printf '\n\n' >> "$T/export"
echo ARCHIVE_CAP_LOCAL=200K >> "$R4/etc/pft-journalcap.env"
PFT_JC_NOW=$((NOW + 11100)) jc "$R4" archive
PFT_JC_NOW=$((NOW + 14700)) jc "$R4" archive
check "size cap: oldest parts go first until the source is <= ARCHIVE_CAP_LOCAL, newest part always kept" \
  "[ \$(find '$A/local' -name '*.export.zst' -printf '%s\n' | awk '{s+=\$1} END {print s}') -le 204800 ] && [ -f '$A/local/20251221T180000Z.export.zst' ] && [ ! -e '$A/local/20251221T150000Z.export.zst' ]"

# restore: a real export stream through the real systemd-journal-remote (skipped only if the binary is missing)
if [ -x /lib/systemd/systemd-journal-remote ]; then
  printf '__REALTIME_TIMESTAMP=1766300000000000\n__MONOTONIC_TIMESTAMP=1\n_BOOT_ID=0123456789abcdef0123456789abcdef\nMESSAGE=restore-marker-1\nSYSLOG_IDENTIFIER=sshd\n\n' | zstd -q > "$T/p1.export.zst"
  printf '__REALTIME_TIMESTAMP=1766300001000000\n__MONOTONIC_TIMESTAMP=2\n_BOOT_ID=0123456789abcdef0123456789abcdef\nMESSAGE=restore-marker-2\nSYSLOG_IDENTIFIER=sudo\n\n' | zstd -q > "$T/p2.export.zst"
  PFT_JC_TEST=1 bash "$SRC/pft-journalcap.sh" restore "$T/p1.export.zst" "$T/p2.export.zst" --to "$T/rest" > "$T/out" 2>&1; rc=$?
  check "restore rebuilds a readable journal from two parts (2 entries, both markers)" \
    "[ $rc -eq 0 ] && grep -q '(2 entries)' '$T/out' && journalctl --file='$T/rest/restored.journal' -o cat 2>/dev/null | grep -c restore-marker | grep -qx 2"
  PFT_JC_TEST=1 bash "$SRC/pft-journalcap.sh" restore "$T/p1.export.zst" --to "$T/rest" > "$T/out" 2>&1; rc=$?
  check "red: restore refuses to overwrite an existing restored.journal (exit 2)" "[ $rc -eq 2 ] && grep -q 'exists' '$T/out'"
else bad "restore: /lib/systemd/systemd-journal-remote missing"; fi

# ---------------------------------------------------------------- metrics textfile + pull validation
PFT_JC_TEST=1 PFT_JC_ROOT="$R4" bash "$SRC/pft-journalcap.sh" metrics "$SRC/tests/fixtures/after-synthetic.json" > "$T/m.prom" 2>&1; rc=$?
check "metrics from a facts file: exit 0, up 1, a rule_ok line per audit rule" \
  "[ $rc -eq 0 ] && grep -qx 'pft_journalcap_up{host=\"sentry\"} 1' '$T/m.prom' && [ \$(grep -c '^pft_journalcap_rule_ok{' '$T/m.prom') -ge 8 ]"
# validate with the wrapper's own validator (pull path): accept ours, refuse a foreign host label and garbage
cat > "$T/val.sh" <<EOS
set -uo pipefail
eval "\$(sed -n '/^valid_textfile() {/,/^}/p' '$SRC/pft-journalcap.sh')"
valid_textfile "\$1" "\$2"
EOS
check "pull validation accepts the sentry textfile for host sentry" "bash '$T/val.sh' '$T/m.prom' sentry >/dev/null"
check "red: pull validation refuses the same file for host validator (label mismatch)" "! bash '$T/val.sh' '$T/m.prom' validator >/dev/null"
printf 'node_load1 3\n' > "$T/junk.prom"
check "red: pull validation refuses a non-pft_journalcap sample" "bash '$T/val.sh' '$T/junk.prom' sentry | grep -q 'bad sample'; [ \${PIPESTATUS[0]} -ne 0 ]"

echo "RESULT: $N checks, fails=$FAILS"
[ "$FAILS" -eq 0 ]
