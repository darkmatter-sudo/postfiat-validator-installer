#!/usr/bin/env bash
# Stub tests for fix/pft-sentry-upstream.sh: docker, nginx and systemctl are stubs, CONF and BACKUP_DIR live
# in a scratch dir, so nothing on the host is touched. Prints 'ok NAME' / 'FAIL NAME: why' and a RESULT line.
# Usage: bash sysattr/tests/test-sentry-upstream.sh [path/to/pft-sentry-upstream.sh]
# ok() always returns 0, so `check && ok || bad` cannot run both branches.
# shellcheck disable=SC2015
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TOOL="$(readlink -f "${1:-$HERE/../fix/pft-sentry-upstream.sh}")"
W="$(mktemp -d -p "${TMPDIR:-$HOME/.cache}")" || exit 2
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/etc"
cat >"$W/bin/docker" <<'EOF'
#!/usr/bin/env bash
[ "${STUB_DOCKER_RC:-0}" = 0 ] || exit "$STUB_DOCKER_RC"
echo "$STUB_IPS"
EOF
cat >"$W/bin/nginx" <<'EOF'
#!/usr/bin/env bash
echo "nginx $*" >>"$STUB_CALLS"
[ "${STUB_NGINX_RC:-0}" = 0 ] && echo "nginx: configuration file test is successful" || echo "nginx: [emerg] stub reject"
exit "${STUB_NGINX_RC:-0}"
EOF
cat >"$W/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$STUB_CALLS"
EOF
chmod 755 "$W/bin/"*
ORIG="# managed by postfiat-validator-installer/sentry/relay-setup.sh
server {
    listen 2559;
    proxy_pass 127.0.0.1:2560;
    proxy_connect_timeout 10s;
    proxy_timeout 1h;
}"
export DOCKER="$W/bin/docker" NGINX="$W/bin/nginx" SYSTEMCTL="$W/bin/systemctl" STUB_CALLS="$W/calls"
export CONF="$W/etc/postfiat-sentry.conf" BACKUP_DIR="$W/bak" PFT_SENTRY_UPSTREAM_TEST=1 STUB_IPS="172.18.0.2 "
printf '%s\n' "$ORIG" >"$W/orig.conf"; cp "$W/orig.conf" "$CONF"
PASS=0; FAILN=0
ok() { PASS=$((PASS + 1)); echo "ok $1"; }
bad() { FAILN=$((FAILN + 1)); echo "FAIL $1: $2"; }
run() { out="$("$TOOL" "$@" 2>&1)"; rc=$?; }
reloads() { grep -c 'systemctl reload nginx' "$STUB_CALLS" 2>/dev/null || true; }

run render
if [ $rc = 0 ] && grep -qx '    server 172.18.0.2:2559 max_fails=1 fail_timeout=30s;' <<<"$out" &&
  grep -qx '    server 127.0.0.1:2560 backup;' <<<"$out" && grep -qx '    proxy_pass pft_sentry_peer;' <<<"$out"; then
  ok render_direct_plus_backup; else bad render_direct_plus_backup "rc=$rc $out"; fi

run check
[ $rc = 4 ] && grep -q '^NOT_APPLIED' <<<"$out" && ok check_not_applied || bad check_not_applied "rc=$rc $out"

: >"$STUB_CALLS"
run apply
if [ $rc = 0 ] && grep -q '^APPLIED upstream=172.18.0.2:2559' <<<"$out" && cmp -s "$W/orig.conf" "$BACKUP_DIR/postfiat-sentry.conf.orig" &&
  grep -q 'server 172.18.0.2:2559' "$CONF" && [ "$(reloads)" = 1 ] && grep -q '^nginx -t' "$STUB_CALLS"; then
  ok apply_backup_test_reload; else bad apply_backup_test_reload "rc=$rc reloads=$(reloads) $out"; fi
[ -z "$(find "$W/etc" -name '.pft-sentry-upstream.*')" ] && ok apply_no_temp_left || bad apply_no_temp_left "temp file left"

run check
[ $rc = 0 ] && grep -q '^OK upstream=172.18.0.2:2559' <<<"$out" && ok check_ok || bad check_ok "rc=$rc $out"

STUB_IPS="172.18.0.7 " run check
[ $rc = 1 ] && grep -q '^DRIFT upstream=172.18.0.2:2559 container_ip=172.18.0.7' <<<"$out" && ok check_drift || bad check_drift "rc=$rc $out"

STUB_IPS="172.18.0.7 " run apply
if [ $rc = 0 ] && grep -q 'server 172.18.0.7:2559' "$CONF" && cmp -s "$W/orig.conf" "$BACKUP_DIR/postfiat-sentry.conf.orig" &&
  ! grep -q '^backup ' <<<"$out"; then ok reapply_keeps_first_backup; else bad reapply_keeps_first_backup "rc=$rc $out"; fi

cp "$CONF" "$W/before-reject"; : >"$STUB_CALLS"
STUB_NGINX_RC=1 STUB_IPS="172.18.0.9 " run apply
if [ $rc = 2 ] && cmp -s "$CONF" "$W/before-reject" && grep -q 'previous file restored' <<<"$out" && [ "$(reloads)" = 0 ]; then
  ok nginx_reject_restores_previous; else bad nginx_reject_restores_previous "rc=$rc reloads=$(reloads) $out"; fi

cp "$CONF" "$W/before-2ip"
STUB_IPS="172.18.0.2 10.9.0.2 " run apply
[ $rc = 2 ] && cmp -s "$CONF" "$W/before-2ip" && grep -q 'need exactly 1' <<<"$out" && ok two_networks_refused || bad two_networks_refused "rc=$rc $out"
STUB_DOCKER_RC=1 run apply
[ $rc = 2 ] && cmp -s "$CONF" "$W/before-2ip" && grep -q 'cannot inspect' <<<"$out" && ok container_missing_refused || bad container_missing_refused "rc=$rc $out"

: >"$STUB_CALLS"
run rollback
if [ $rc = 0 ] && cmp -s "$CONF" "$W/orig.conf" && grep -q '^ROLLED_BACK' <<<"$out" && [ "$(reloads)" = 1 ]; then
  ok rollback_byte_identical; else bad rollback_byte_identical "rc=$rc $out"; fi
run check
[ $rc = 4 ] && ok check_after_rollback || bad check_after_rollback "rc=$rc $out"

echo "# edited by hand" >>"$CONF"; cp "$CONF" "$W/hand"
run apply
[ $rc = 2 ] && cmp -s "$CONF" "$W/hand" && grep -q 'differs from the backup' <<<"$out" && ok stale_backup_refused || bad stale_backup_refused "rc=$rc $out"

out="$(env -u PFT_SENTRY_UPSTREAM_TEST "$TOOL" apply 2>&1)"; rc=$?
if [ "$(id -u)" -ne 0 ]; then
  [ $rc = 2 ] && grep -q 'run as root' <<<"$out" && ok root_required || bad root_required "rc=$rc $out"
fi
run bogus
[ $rc = 3 ] && ok usage_rc3 || bad usage_rc3 "rc=$rc"

echo "RESULT $PASS/$((PASS + FAILN)) passed"
[ "$FAILN" -eq 0 ]
