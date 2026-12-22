# shellcheck shell=bash
# journalcap_apply.sh - plan / apply / rollback / confhash for pft-journalcap. Sourced by pft-journalcap.sh, which sets
# R (path prefix, tests only), DRY (0|1), CONF and the tool variables below; nothing here runs on load.
#
# What apply changes (all paths below; `pft-journalcap plan` prints every body):
#   system journal   explicit SystemMaxUse (journald.conf.d drop-in); journald restarted once to load it
#   node logs        own journal namespace NODE_NAMESPACE (journald@NS.conf with its own cap, unsealed: node logs are
#                    not security events) by a LogNamespace= drop-in for pft-logship-dockerlog@.service; the bridges
#                    are restarted (they resume from their saved position). postfiatd itself is never touched.
#   logship          the updated pft-logship (reads the bridge entries in DOCKER_NAMESPACE) + DOCKER_NAMESPACE=NS in
#                    /etc/pft-logship.env, so its check keeps finding the node lines.
#   peer forwarding  a second, separately capped pair next to pft-logship: pft-journalcap-upload-node.service sends the
#                    namespace journal to the peer's pft-journalcap-remote-node.socket (TCP NODE_PORT, same mutual-TLS
#                    keys as pft-logship, UFW allow from the peer address only), stored in PEER_NODE_DIR and capped by
#                    pft-journalcap-vacuum-node.timer.
#   security archive pft-journalcap-archive.timer: hourly compressed export of the security subset of this host's
#                    journal and of the peer's received journal, kept KEEP_DAYS_LOCAL / KEEP_DAYS_PEER days. The first
#                    apply seeds it with every security entry still in the journals before journald is restarted
#                    with the new cap and vacuumed.
# Every file apply writes is backed up once (or recorded as absent) in STATE_DIR/manifest before the first write;
# rollback restores each backup byte-identically, removes what was absent, removes the UFW rule, and keeps the data
# (namespace journal, received node journals, archive) unless --purge-data. `confhash` prints sha256 of every managed
# path, so "before == after rollback" and "after apply == after re-apply" are one diff each.

STATE_DIR=/var/lib/pft-journalcap
BACKUP_DIR=$STATE_DIR/backup
MANIFEST=$STATE_DIR/manifest
LOGSHIP_CONF=/etc/pft-logship.env
LOGSHIP_BIN=/usr/local/sbin/pft-logship
TLS_DIR=/etc/pft-logship/tls
SELF_BIN=/usr/local/sbin/pft-journalcap
LIB_DIR=/usr/local/lib/pft-journalcap
SYS_DROPIN=/etc/systemd/journald.conf.d/pft-journalcap.conf
BRIDGE_DROPIN=/etc/systemd/system/pft-logship-dockerlog@.service.d/pft-journalcap.conf
UNIT_DIR=/etc/systemd/system
UPLOAD_CRED=/run/credentials/pft-journalcap-upload-node.service
UNITS_ENABLE="pft-journalcap-remote-node.socket pft-journalcap-upload-node.service pft-journalcap-vacuum-node.timer pft-journalcap-archive.timer"
PULL_PEER=sentry   # the validator runs Prometheus and pulls the sentry's textfile; the sentry pulls nothing
units_enable() { echo "$UNITS_ENABLE$([ "$HOST_LABEL" = validator ] && echo " pft-journalcap-pull@$PULL_PEER.timer")"; }

ns_conf() { echo "/etc/systemd/journald@$NODE_NAMESPACE.conf"; }
lib_files() { echo "journalcap_audit.py journalcap_apply.sh journalcap_archive.sh"; }

# every path apply may write, in apply order (confhash, plan and rollback walk the same list)
managed_paths() {
  local f
  echo "$SELF_BIN"
  for f in $(lib_files); do echo "$LIB_DIR/$f"; done
  echo "$LOGSHIP_BIN"
  ns_conf
  echo "$SYS_DROPIN"
  echo "$BRIDGE_DROPIN"
  echo "$LOGSHIP_CONF"
  for f in pft-journalcap-upload-node.service pft-journalcap-remote-node.socket pft-journalcap-remote-node.service \
    pft-journalcap-vacuum-node.service pft-journalcap-vacuum-node.timer pft-journalcap-archive.service \
    pft-journalcap-archive.timer; do echo "$UNIT_DIR/$f"; done
  if [ "$HOST_LABEL" = validator ]; then echo "$UNIT_DIR/pft-journalcap-pull@.service"; echo "$UNIT_DIR/pft-journalcap-pull@.timer"; fi
}

# ---------------------------------------------------------------- renderers (pure: config in, file body out)

render_sys_dropin() {
  printf '# pft-journalcap: explicit cap for the system journal (node logs live in namespace %s)\n' "$NODE_NAMESPACE"
  printf '[Journal]\nSystemMaxUse=%s\n' "$SYSTEM_MAX_USE"
}
render_ns_conf() {
  printf '# pft-journalcap: node-log namespace %s (pft-logship-dockerlog bridges), capped on its own.\n' "$NODE_NAMESPACE"
  printf '# Unsealed: node logs are not security events (those stay in the sealed system journal).\n'
  printf '[Journal]\nStorage=persistent\nSeal=no\nSystemMaxUse=%s\n' "$NODE_MAX_USE"
}
render_bridge_dropin() {
  printf '# pft-journalcap: container logs go to their own journal namespace, not the system journal\n'
  printf '[Service]\nLogNamespace=%s\n' "$NODE_NAMESPACE"
}
render_logship_conf() { # CURRENT_BODY -> the same body with exactly one DOCKER_NAMESPACE=NS line
  printf '%s\n' "$1" | grep -v '^DOCKER_NAMESPACE=' || true
  printf 'DOCKER_NAMESPACE=%s\n' "$NODE_NAMESPACE"
}
render_upload_node() { # PEER_URL_HOST
  printf '# pft-journalcap: send the node-log namespace journal to the peer (separate from pft-logship'"'"'s upload)\n'
  printf '[Unit]\nDescription=pft-journalcap: upload node-log journal %s to the peer\n' "$NODE_NAMESPACE"
  printf 'Wants=network-online.target\nAfter=network-online.target\nStartLimitIntervalSec=0\n[Service]\n'
  printf 'DynamicUser=yes\nUser=pft-journalcap-upload\nSupplementaryGroups=systemd-journal\n'
  printf 'StateDirectory=pft-journalcap-upload-node\nLoadCredential=host.key:%s/host.key\n' "$TLS_DIR"
  # systemd-journal-upload reads journal-upload.conf(.d) first (pft-logship sets URL= there) and then refuses a
  # second --url: give this instance an empty config view so only its own command line counts
  printf 'TemporaryFileSystem=/etc/systemd/journal-upload.conf.d:ro\nBindReadOnlyPaths=/dev/null:/etc/systemd/journal-upload.conf\n'
  printf 'ExecStart=/lib/systemd/systemd-journal-upload --save-state=/var/lib/pft-journalcap-upload-node/state'
  printf ' --directory=%s --url=https://%s:%s' "$(ns_dir)" "${1:-<peer>}" "$NODE_PORT"
  printf ' --key=%s/host.key --cert=%s/host.crt --trust=%s/ca.crt\n' "$UPLOAD_CRED" "$TLS_DIR" "$TLS_DIR"
  printf 'Restart=always\nRestartSec=10\nWatchdogSec=3min\nLockPersonality=yes\nMemoryDenyWriteExecute=yes\n'
  printf 'PrivateDevices=yes\nProtectProc=invisible\nProtectControlGroups=yes\nProtectHome=yes\nProtectHostname=yes\n'
  printf 'ProtectKernelLogs=yes\nProtectKernelModules=yes\nProtectKernelTunables=yes\n'
  printf 'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6\nRestrictNamespaces=yes\nRestrictRealtime=yes\n'
  printf 'SystemCallArchitectures=native\n[Install]\nWantedBy=multi-user.target\n'
}
render_remote_socket() {
  printf '# pft-journalcap: receive the peer'"'"'s node-log journal (UFW: peer address only)\n'
  printf '[Unit]\nDescription=pft-journalcap: peer node-log journal receiver socket\n[Socket]\nListenStream=%s\n' "$NODE_PORT"
  printf '[Install]\nWantedBy=sockets.target\n'
}
render_remote_service() {
  printf '# pft-journalcap: store the peer'"'"'s node-log journal in %s (cap: pft-journalcap-vacuum-node.timer)\n' "$PEER_NODE_DIR"
  printf '[Unit]\nDescription=pft-journalcap: peer node-log journal receiver\n'
  printf 'Requires=pft-journalcap-remote-node.socket\n[Service]\n'
  printf 'ExecStart=/lib/systemd/systemd-journal-remote --listen-https=-3 --output=%s/ --split-mode=host' "$PEER_NODE_DIR"
  printf ' --seal=false --key=%s/host.key --cert=%s/host.crt --trust=%s/ca.crt\n' "$TLS_DIR" "$TLS_DIR" "$TLS_DIR"
  printf 'User=systemd-journal-remote\nLogsDirectory=journal/%s\n' "$(basename "$PEER_NODE_DIR")"
  # same for systemd-journal-remote: pft-logship's journal-remote.conf.d sets ServerKeyFile= ("Key file specified twice")
  printf 'TemporaryFileSystem=/etc/systemd/journal-remote.conf.d:ro\nBindReadOnlyPaths=/dev/null:/etc/systemd/journal-remote.conf\n'
  printf 'LockPersonality=yes\nMemoryDenyWriteExecute=yes\nNoNewPrivileges=yes\nPrivateDevices=yes\nPrivateNetwork=yes\n'
  printf 'PrivateTmp=yes\nProtectProc=invisible\nProtectClock=yes\nProtectControlGroups=yes\nProtectHome=yes\n'
  printf 'ProtectHostname=yes\nProtectKernelLogs=yes\nProtectKernelModules=yes\nProtectKernelTunables=yes\n'
  printf 'ProtectSystem=strict\nRestrictAddressFamilies=AF_UNIX AF_INET AF_INET6\nRestrictNamespaces=yes\n'
  printf 'RestrictRealtime=yes\nRestrictSUIDSGID=yes\nSystemCallArchitectures=native\nWatchdogSec=3min\n'
}
render_vacuum_service() {
  printf '# pft-journalcap: cap the peer'"'"'s node-log journal (archived files only; the active file is never removed)\n'
  # the receiver creates the store (LogsDirectory=) on the peer's first upload: until then skip, do not fail
  printf '[Unit]\nDescription=pft-journalcap: cap received peer node-log journals\nConditionPathIsDirectory=%s\n' "$PEER_NODE_DIR"
  printf '[Service]\nType=oneshot\n'
  printf 'ExecStart=journalctl --directory=%s --vacuum-size=%s\n' "$PEER_NODE_DIR" "$PEER_NODE_CAP"
}
render_vacuum_timer() {
  printf '[Unit]\nDescription=pft-journalcap: hourly cap of received peer node-log journals\n[Timer]\nOnCalendar=hourly\n'
  printf 'Persistent=true\n[Install]\nWantedBy=timers.target\n'
}
render_archive_service() {
  printf '# pft-journalcap: hourly security archive (this host + the peer'"'"'s received journal) and textfile metrics\n'
  printf '[Unit]\nDescription=pft-journalcap: security archive + retention metrics\n[Service]\nType=oneshot\n'
  printf 'ExecStart=%s archive\n' "$SELF_BIN"
  printf '# exit 1 = a failed rule: reported through pft_journalcap_rule_ok, the unit itself did its job\n'
  printf 'SuccessExitStatus=1\nExecStartPost=%s metrics --textfile\nNice=15\nIOSchedulingClass=idle\n' "$SELF_BIN"
  printf 'TimeoutStartSec=30min\n'
}
render_archive_timer() {
  printf '[Unit]\nDescription=pft-journalcap: hourly security archive\n[Timer]\nOnCalendar=*-*-* *:05:00\n'
  printf 'AccuracySec=30s\nPersistent=true\n[Install]\nWantedBy=timers.target\n'
}
render_pull_service() {
  printf '# pft-journalcap: copy peer host %%i'"'"'s pft_journalcap textfile to this host'"'"'s exporter (PULL_SSH)\n'
  printf '[Unit]\nDescription=pft-journalcap: pull peer %%i textfile\nAfter=network-online.target\nWants=network-online.target\n'
  printf '[Service]\nType=oneshot\nExecStart=%s pull --host %%i\nTimeoutStartSec=60\n' "$SELF_BIN"
}
render_pull_timer() {
  printf '[Unit]\nDescription=pft-journalcap: pull peer %%i textfile hourly (the peer writes at :05)\n[Timer]\n'
  printf 'OnCalendar=*-*-* *:25:00\nAccuracySec=30s\nPersistent=true\n[Install]\nWantedBy=timers.target\n'
}
render_ufw() { # [ADDR] [allow|delete allow]
  printf '%s %s proto tcp from %s to any port %s comment pft-journalcap\n' "$UFW" "${2:-allow}" "${1:-<peer>}" "$NODE_PORT"
}

ns_dir() { echo "$JOURNAL_ROOT/$(cat "$R/etc/machine-id" 2>/dev/null || echo '<machine-id>').$NODE_NAMESPACE"; }

# ---------------------------------------------------------------- actions (print every step; --dry-run only prints)

mask() { # TEXT -> TEXT with both host addresses hidden, so plan/apply/rollback output can be published as is
  local t="$1"
  [ -n "$PEER_ADDR" ] && t="${t//"$PEER_ADDR"/<peer>}"
  [ -n "$SELF_ADDR" ] && t="${t//"$SELF_ADDR"/<self>}"
  printf '%s\n' "$t"
}
act() { # CMD... : print (masked) and run unless --dry-run; rc of the command
  mask "+ $*"
  [ "$DRY" -eq 1 ] && return 0
  "$@"
}
bkname() { printf '%s' "$1" | sed 's|/|%|g'; }

remember() { # PATH: record the original state of PATH once (backup copy or "absent") before its first write
  local p="$1" st
  [ "$DRY" -eq 1 ] && return 0
  mkdir -p "$R$BACKUP_DIR" && chmod 700 "$R$STATE_DIR"
  if [ -f "$R$MANIFEST" ] && awk -v p="$p" '$2 == p { f = 1 } END { exit !f }' "$R$MANIFEST"; then return 0; fi
  if [ -e "$R$p" ]; then
    cp -p "$R$p" "$R$BACKUP_DIR/$(bkname "$p")" || return 1
    st="existed $p $(sha256sum < "$R$p" | cut -d' ' -f1)"
  else st="absent $p -"; fi
  printf '%s\n' "$st" >> "$R$MANIFEST"
}

put() { # PATH MODE BODY : write when different; "=" when already identical (idempotent)
  local p="$1" mode="$2" body="$3"
  if [ -f "$R$p" ] && [ "$(cat "$R$p")" = "$body" ] && [ "$(stat -c %a "$R$p")" = "$mode" ]; then
    echo "= $p unchanged"; return 0
  fi
  echo "+ write $p ($mode)"
  if [ "$DRY" -eq 1 ]; then mask "$body" | sed 's/^/    /'; return 0; fi
  remember "$p" || return 1
  CHANGED=1
  mkdir -p "$(dirname "$R$p")" && printf '%s\n' "$body" > "$R$p.jc-tmp" && chmod "$mode" "$R$p.jc-tmp" \
    && mv -f "$R$p.jc-tmp" "$R$p"
}
put_file() { # PATH MODE SRC : install SRC when its bytes differ
  local p="$1" mode="$2" src="$3"
  [ -f "$src" ] || { echo "pft-journalcap: source $src missing (run from the journalcap/ folder)" >&2; return 3; }
  if [ -f "$R$p" ] && cmp -s "$src" "$R$p" && [ "$(stat -c %a "$R$p")" = "$mode" ]; then
    echo "= $p unchanged"; return 0
  fi
  echo "+ install $p ($mode) from $(basename "$src")"
  [ "$DRY" -eq 1 ] && return 0
  remember "$p" || return 1
  CHANGED=1
  mkdir -p "$(dirname "$R$p")" && install -m "$mode" "$src" "$R$p"
}

need_conf() {
  [[ "$HOST_LABEL" =~ ^(validator|sentry)$ ]] || { echo "pft-journalcap: HOST must be validator or sentry ($CONF)" >&2; return 3; }
  [[ "$NODE_NAMESPACE" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "pft-journalcap: bad NODE_NAMESPACE" >&2; return 3; }
  if ! [[ "$NODE_PORT" =~ ^[0-9]+$ ]] || [ "$NODE_PORT" -le 1024 ] || [ "$NODE_PORT" -eq 19532 ]; then
    echo "pft-journalcap: bad NODE_PORT (> 1024, not pft-logship's 19532)" >&2; return 3
  fi
  local v
  for v in SYSTEM_MAX_USE NODE_MAX_USE PEER_NODE_CAP; do
    [[ "${!v}" =~ ^[0-9]+[KMGT]?$ ]] || { echo "pft-journalcap: bad $v '${!v}'" >&2; return 3; }
  done
  [ -n "$PEER_ADDR" ] || { echo "pft-journalcap: PEER_ADDR not set in $LOGSHIP_CONF (pft-logship must be applied first)" >&2; return 3; }
  [ -n "$BRIDGES" ] || { echo "pft-journalcap: DOCKER_CONTAINERS empty in $LOGSHIP_CONF (no node-log bridge to move)" >&2; return 3; }
  for v in host.key host.crt ca.crt; do
    [ -f "$R$TLS_DIR/$v" ] || { echo "pft-journalcap: $TLS_DIR/$v missing (pft-logship keys)" >&2; return 3; }
  done
  [ -f "$LOGSHIP_SRC" ] || { echo "pft-journalcap: $LOGSHIP_SRC missing (the updated pft-logship from ../logship)" >&2; return 3; }
  return 0
}

ufw_has_rule() { # 0 if `ufw status` lists exactly our rule (port, ALLOW, peer address, comment)
  local out
  out="$("$UFW" status 2>/dev/null)"
  awk -v p="$NODE_PORT/tcp" -v a="$PEER_ADDR" '$1 == p && $2 == "ALLOW" && $3 == a && /# pft-journalcap$/ { f = 1 }
    END { exit !f }' <<< "$out"
}

do_apply() {
  local f c rc=0 logship_body
  need_conf || return 3
  CHANGED=0
  echo "pft-journalcap apply$([ "$DRY" -eq 1 ] && echo ' --dry-run') - $(date -u +%FT%TZ) - host $HOST_LABEL"
  # 1. programs
  put_file "$SELF_BIN" 755 "$HERE/pft-journalcap.sh" || return 1
  for f in $(lib_files); do put_file "$LIB_DIR/$f" 644 "$HERE/$f" || return 1; done
  put_file "$LOGSHIP_BIN" 755 "$LOGSHIP_SRC" || return 1
  # 2. journald caps + node namespace + bridge drop-in + logship conf
  local c0=$CHANGED j_sys j_ns b_changed
  CHANGED=0; put "$(ns_conf)" 644 "$(render_ns_conf)" || return 1; j_ns=$CHANGED
  CHANGED=0; put "$SYS_DROPIN" 644 "$(render_sys_dropin)" || return 1; j_sys=$CHANGED
  CHANGED=0; put "$BRIDGE_DROPIN" 644 "$(render_bridge_dropin)" || return 1; b_changed=$CHANGED
  CHANGED=$((c0 | j_ns | j_sys | b_changed))
  logship_body="$(cat "$R$LOGSHIP_CONF")"
  put "$LOGSHIP_CONF" 600 "$(render_logship_conf "$logship_body")" || return 1
  # 3. units (a running upload/receiver keeps its old definition until restarted: see 6.)
  local c1=$CHANGED u_changed
  CHANGED=0; put "$UNIT_DIR/pft-journalcap-upload-node.service" 644 "$(render_upload_node "$PEER_ADDR")" || return 1
  put "$UNIT_DIR/pft-journalcap-remote-node.service" 644 "$(render_remote_service)" || return 1
  u_changed=$CHANGED; CHANGED=$((c1 | u_changed))
  put "$UNIT_DIR/pft-journalcap-remote-node.socket" 644 "$(render_remote_socket)" || return 1
  put "$UNIT_DIR/pft-journalcap-vacuum-node.service" 644 "$(render_vacuum_service)" || return 1
  put "$UNIT_DIR/pft-journalcap-vacuum-node.timer" 644 "$(render_vacuum_timer)" || return 1
  put "$UNIT_DIR/pft-journalcap-archive.service" 644 "$(render_archive_service)" || return 1
  put "$UNIT_DIR/pft-journalcap-archive.timer" 644 "$(render_archive_timer)" || return 1
  if [ "$HOST_LABEL" = validator ]; then
    put "$UNIT_DIR/pft-journalcap-pull@.service" 644 "$(render_pull_service)" || return 1
    put "$UNIT_DIR/pft-journalcap-pull@.timer" 644 "$(render_pull_timer)" || return 1
  fi
  # 4. UFW rule (peer address only)
  if [ "$DRY" -eq 0 ] && ufw_has_rule; then echo "= ufw rule for $NODE_PORT/tcp from <peer> present"
  else
    # shellcheck disable=SC2046  # word splitting of the rendered rule is intended
    act $(render_ufw "$PEER_ADDR") || return 1
    [ "$DRY" -eq 1 ] || { remember "ufw:$NODE_PORT" || return 1; }
  fi
  # 5. seed the security archive once (no local cursor yet) BEFORE the vacuum below shrinks the system journal
  if [ ! -s "$R$ARCHIVE_DIR/local/.cursor" ]; then
    echo "+ seed the security archive (pft-journalcap archive) before the system journal is vacuumed"
    if [ "$DRY" -eq 0 ]; then do_archive || { echo "pft-journalcap: archive seed failed: journald not restarted, nothing vacuumed" >&2; return 1; }; fi
  fi
  # 6. reload; journald + bridges only when their config changed (never postfiatd)
  if [ "$CHANGED" -eq 1 ] || [ "$DRY" -eq 1 ]; then
    act "$SYSTEMCTL" daemon-reload || return 1
  fi
  if [ "$j_sys" -eq 1 ] || [ "$DRY" -eq 1 ]; then
    act "$SYSTEMCTL" restart systemd-journald.service || return 1
    act "$JOURNALCTL" --vacuum-size="$SYSTEM_MAX_USE" || rc=1
  fi
  if [ "$j_ns" -eq 1 ] && [ "$DRY" -eq 0 ] && "$SYSTEMCTL" is-active -q "systemd-journald@$NODE_NAMESPACE.service"; then
    act "$SYSTEMCTL" restart "systemd-journald@$NODE_NAMESPACE.service" || return 1
  fi
  if [ "$b_changed" -eq 1 ] || [ "$DRY" -eq 1 ]; then
    for c in $BRIDGES; do act "$SYSTEMCTL" restart "pft-logship-dockerlog@$c.service" || return 1; done
  fi
  if [ "$u_changed" -eq 1 ] && [ "$DRY" -eq 0 ]; then
    act "$SYSTEMCTL" try-restart pft-journalcap-upload-node.service pft-journalcap-remote-node.service || return 1
  fi
  act mkdir -p "$R$ARCHIVE_DIR/local" "$R$ARCHIVE_DIR/peer" || return 1
  act chmod 700 "$R$ARCHIVE_DIR" || return 1
  # shellcheck disable=SC2046  # unit list
  act "$SYSTEMCTL" enable --now $(units_enable) || return 1
  if [ "$DRY" -eq 1 ]; then echo "dry-run: nothing changed"
  elif [ "$CHANGED" -eq 0 ]; then echo "already applied: nothing changed"
  else echo "applied. Next: sudo pft-integrity accept --reason 'pft-journalcap apply', then pft-journalcap audit"; fi
  return $rc
}

drop_state() { # after a complete rollback: remove the backups and the manifest. R is empty on a live host (only the
  # tests set a prefix), so guard the constants, never R itself (a :? guard on R aborted every live rollback here)
  rm -rf "$R${BACKUP_DIR:?}" && rm -f "$R${MANIFEST:?}"
}
do_rollback() {
  local kind p sum c rc=0 units
  echo "pft-journalcap rollback$([ "$DRY" -eq 1 ] && echo ' --dry-run') - $(date -u +%FT%TZ)"
  if [ ! -f "$R$MANIFEST" ]; then echo "= nothing to roll back (no $MANIFEST)"; return 0; fi
  units="$(units_enable) pft-journalcap-remote-node.service"
  # shellcheck disable=SC2086  # unit list
  act "$SYSTEMCTL" disable --now $units || rc=1
  while read -r kind p sum; do
    case "$kind:$p" in
      *:ufw:*)
        if [ -n "$PEER_ADDR" ]; then
          # shellcheck disable=SC2046  # word splitting of the rendered rule is intended
          act $(render_ufw "$PEER_ADDR" "delete allow") || rc=1
        else echo "= PEER_ADDR unknown: delete the pft-journalcap UFW rule by hand (ufw status numbered)"; rc=1; fi ;;
      existed:*)
        act cp -p "$R$BACKUP_DIR/$(bkname "$p")" "$R$p" || { rc=1; continue; }
        if [ "$DRY" -eq 0 ] && [ "$(sha256sum < "$R$p" | cut -d' ' -f1)" != "$sum" ]; then
          echo "FAIL restored $p does not match its backup hash"; rc=1
        fi ;;
      absent:*) act rm -f "$R$p" || rc=1 ;;
    esac
  done < <(tac "$R$MANIFEST")
  [ "$DRY" -eq 1 ] || rm -f "$R$TEXTFILE_DIR/pft_journalcap_$HOST_LABEL.prom" "$R$TEXTFILE_DIR/pft_journalcap_$PULL_PEER.prom"
  for p in "$(dirname "$BRIDGE_DROPIN")" "$LIB_DIR"; do
    [ -d "$R$p" ] && [ -z "$(ls -A "$R$p")" ] && act rmdir "$R$p"
  done
  act "$SYSTEMCTL" daemon-reload || rc=1
  act "$SYSTEMCTL" restart systemd-journald.service || rc=1
  for c in $BRIDGES; do act "$SYSTEMCTL" restart "pft-logship-dockerlog@$c.service" || rc=1; done
  act "$SYSTEMCTL" stop "systemd-journald@$NODE_NAMESPACE.service" || rc=1
  if [ "$rc" -eq 0 ] && [ "$DRY" -eq 0 ]; then
    drop_state
  fi
  if [ "$PURGE_DATA" -eq 1 ]; then
    act rm -rf "$R$ARCHIVE_DIR" "$R$PEER_NODE_DIR" "$R$(ns_dir)" || rc=1
  else
    echo "kept: archive $ARCHIVE_DIR, received node journals $PEER_NODE_DIR, namespace journal (--purge-data removes them)"
  fi
  [ "$rc" -eq 0 ] && echo "rolled back. Next: sudo pft-integrity accept --reason 'pft-journalcap rollback'"
  return $rc
}

do_confhash() { # sha256 (or ABSENT) of every managed path + the UFW rule state, sorted: diff two runs
  local p
  while read -r p; do
    if [ -f "$R$p" ]; then printf '%s  %s %s\n' "$(sha256sum < "$R$p" | cut -d' ' -f1)" "$(stat -c %a "$R$p")" "$p"
    else printf '%-64s  -   %s\n' ABSENT "$p"; fi
  done < <(managed_paths)
  if ufw_has_rule; then echo "ufw-rule-present  -   ufw:$NODE_PORT/tcp<-peer"
  else echo "ufw-rule-absent   -   ufw:$NODE_PORT/tcp<-peer"; fi
}

do_plan() {
  local DRY=1
  echo "pft-journalcap plan - $(date -u +%FT%TZ) - host ${HOST_LABEL:-<unset>}"
  echo "namespace $NODE_NAMESPACE cap $NODE_MAX_USE | system cap $SYSTEM_MAX_USE | peer node store $PEER_NODE_CAP on TCP $NODE_PORT"
  echo "archive $ARCHIVE_DIR: local keep $KEEP_DAYS_LOCAL d (cap $ARCHIVE_CAP_LOCAL), peer keep $KEEP_DAYS_PEER d (cap $ARCHIVE_CAP_PEER)"
  echo "bridges moved: ${BRIDGES:-<none>} | backups: $( [ -f "$R$MANIFEST" ] && echo "$(wc -l < "$R$MANIFEST") recorded" || echo none)"
  echo
  do_apply
}
