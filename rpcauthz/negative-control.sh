#!/usr/bin/env bash
# Negative control: a THROWAWAY standalone postfiatd (-a, no peers, fresh genesis) whose cfg is the installer's port
# layout with `admin = 0.0.0.0` planted on both admin ports (tests/fixtures/planted-open-admin.cfg), on its own
# throwaway Docker network, RPC published on host 127.0.0.1 only. pft-rpcauthz must flag it (exit 1, static findings
# for both ports and admin methods ALLOWED from the network vantages). The live node is never touched.
#   negative-control.sh [extra pft-rpcauthz check args, e.g. --other-exec "ssh relay" --self-addr ADDR]
# Exit 0 = control flagged as expected, 1 = control NOT flagged (checker is blind), 2 = setup error.
set -euo pipefail
here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
NAME=${NAME:-pft-rpcauthz-negctl}
NET=${NET:-pft-rpcauthz-negctl-net}
IMAGE=${IMAGE:-agtipft/postfiatd:testnet-light-latest}
HPORT=${HPORT:-15905}
DOCKER=${DOCKER:-docker}
work=$(mktemp -d)
remove() {
	"$DOCKER" rm -f "$NAME" >/dev/null 2>&1 || true
	"$DOCKER" network rm "$NET" >/dev/null 2>&1 || true
}
remove
trap 'remove; rm -rf "$work"' EXIT
{
	cat "$here/tests/fixtures/planted-open-admin.cfg"
	printf '\n[node_db]\ntype=NuDB\npath=/tmp/negctl/nudb\n\n[database_path]\n/tmp/negctl/db\n\n'
	printf '[debug_logfile]\n/tmp/negctl/debug.log\n\n[node_size]\ntiny\n'
} >"$work/postfiatd.cfg"
chmod 644 "$work/postfiatd.cfg"
echo "# planted admin lines: $(grep -n '^admin' "$work/postfiatd.cfg" | paste -sd' ')"
"$DOCKER" network create "$NET" >/dev/null
"$DOCKER" run -d --name "$NAME" --network "$NET" --memory 1g \
	-p "127.0.0.1:$HPORT:5005" -p "127.0.0.1:$((HPORT + 1)):6005" -p "127.0.0.1:$((HPORT + 2)):6006" \
	-v "$work/postfiatd.cfg:/etc/postfiatd/postfiatd.cfg:ro" \
	--entrypoint /usr/local/bin/postfiatd "$IMAGE" --conf /etc/postfiatd/postfiatd.cfg -a --start >/dev/null
for _ in $(seq 1 40); do
	if "$DOCKER" exec "$NAME" curl -s -m 2 http://127.0.0.1:5005 -d '{"method":"server_info"}' 2>/dev/null \
		| grep -q '"server_state" *: *"full"'; then
		up=1
		break
	fi
	sleep 1
done
[ "${up:-0}" = 1 ] || { echo "negative control: standalone did not reach full" >&2; exit 2; }
echo "# throwaway standalone up: $NAME on network $NET, image $IMAGE"
set +e
"$here/pft-rpcauthz.sh" check --container "$NAME" "$@" | tee "$work/out"
rc=${PIPESTATUS[0]}
set -e
echo "# pft-rpcauthz exit=$rc"
static=$(grep -c '^FINDING static ' "$work/out" || true)
admin_allowed=$(grep -cE '^FINDING (host_loopback|node_net) .*\(admin\): expected deny, got allowed' "$work/out" || true)
echo "# control grade: rc=$rc (want 1) static findings=$static (want 2) admin-allowed findings=$admin_allowed (want >0)"
if [ "$rc" = 1 ] && [ "$static" = 2 ] && [ "$admin_allowed" -gt 0 ]; then
	echo "NEGATIVE CONTROL: FLAGGED (as expected)"
	exit 0
fi
echo "NEGATIVE CONTROL: NOT FLAGGED"
exit 1
