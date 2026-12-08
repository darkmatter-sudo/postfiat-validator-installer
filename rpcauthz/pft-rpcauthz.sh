#!/usr/bin/env bash
# pft-rpcauthz — what does postfiatd actually AUTHORIZE on its RPC/WS ports, from where?
#
# Loopback-binding and TCP-connect checks say whether a port is open; this asks the node. For every RPC/WS port in
# the container's postfiatd.cfg [server] list it sends ONLY read-only methods (server_info, peers, validator_info,
# argument-free log_level, consensus_info) from four vantages and judges each answer against policy/expected.yaml:
#   host_loopback   host 127.0.0.1 -> the published host port (or the container port number if unpublished)
#   node_net        a throwaway container on the node's own Docker network(s) -> container IP
#   default_bridge  a throwaway container on Docker's default bridge -> container IP(s)
#   other_host      the peer host -> this host's address (via --other-exec CMD, or --other-results FILE
#                   produced by `pft-rpcauthz.sh probe-other` on the peer)
# Throwaway probe containers use the node's own image (python3 inside), --rm, read-only, all caps dropped.
# Addresses are never printed (results carry vantage/port/scheme/method only). Changes nothing.
#
# Usage:
#   pft-rpcauthz.sh check [--container NAME] [--policy FILE] [--json] [--self-addr ADDR]
#                         [--other-exec "ssh HOST" | --other-results FILE] [--cfg FILE] [--keep DIR]
#   pft-rpcauthz.sh probe-other --target ADDR --endpoints "PORT:SCHEME ..."   (JSON lines on stdout)
#   pft-rpcauthz.sh endpoints [--container NAME]      host-side "PORT:SCHEME ..." list for probe-other
# Exit: 0 complete run, no findings | 1 complete run, findings | 2 config/execution error (incomplete) | 3 usage
set -euo pipefail

here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
CORE="$here/pft_rpcauthz.py"
PY=${PY:-python3}
DOCKER=${DOCKER:-docker}
CONTAINER=postfiatd
POLICY="$here/policy/expected.yaml"
JSON=0
OTHER_EXEC=""
OTHER_RESULTS=""
SELF_ADDR=""
CFG=""
KEEP=""

die() { echo "pft-rpcauthz: $*" >&2; exit 2; }
usage() { sed -n '2,24p' "$0" >&2; exit 3; }

# Host-side endpoints of every cfg RPC/WS port: published host port(s) bound to loopback/any, else the container
# port number itself (so an unpublished port is still really probed, not assumed closed).
host_endpoints() { # $1 inspect-json $2 ports-json
	jq -r --argjson ports "$2" '
	  .[0].HostConfig.PortBindings as $pb
	  | [$ports[] as $p | $p.protocols[] as $s
	     | ( [ ($pb["\($p.port)/tcp"] // [])[] | select(.HostIp == "" or .HostIp == "0.0.0.0" or .HostIp == "127.0.0.1"
	           or .HostIp == "::") | .HostPort ] ) as $hp
	     | (if ($hp | length) > 0 then $hp[] else ($p.port | tostring) end) + ":" + $s ]
	  | unique | join(" ")' <<<"$1"
}

container_endpoints() { # $1 inspect-json $2 ports-json $3 network-name|"" (all)
	jq -r --argjson ports "$2" --arg net "$3" '
	  [ .[0].NetworkSettings.Networks | to_entries[] | select($net == "" or .key == $net) | .value.IPAddress
	    | select(. != "") ] as $ips
	  | [ $ips[] as $ip | $ports[] as $p | $p.protocols[] as $s | "\($ip):\($p.port):\($s)" ] | join(" ")' <<<"$1"
}

probe_in_container() { # $1 vantage $2 network $3 image $4.. endpoints
	local v=$1 net=$2 img=$3
	shift 3
	local args=()
	for e in "$@"; do args+=(--endpoint "$e"); done
	"$DOCKER" run --rm --network "$net" --read-only --cap-drop ALL --security-opt no-new-privileges \
		--memory 128m --pids-limit 64 --user 65534:65534 --entrypoint python3 \
		-v "$CORE:/rpcauthz/pft_rpcauthz.py:ro" "$img" -I /rpcauthz/pft_rpcauthz.py probe --vantage "$v" "${args[@]}"
}

cmd=${1:-}
[ -n "$cmd" ] || usage
shift
while [ $# -gt 0 ]; do
	case "$1" in
	--container) CONTAINER=$2; shift 2 ;;
	--policy) POLICY=$2; shift 2 ;;
	--json) JSON=1; shift ;;
	--other-exec) OTHER_EXEC=$2; shift 2 ;;
	--other-results) OTHER_RESULTS=$2; shift 2 ;;
	--self-addr) SELF_ADDR=$2; shift 2 ;;
	--cfg) CFG=$2; shift 2 ;;
	--keep) KEEP=$2; shift 2 ;;
	--target) TARGET=$2; shift 2 ;;
	--endpoints) ENDPOINTS=$2; shift 2 ;;
	-h | --help) usage ;;
	*) echo "unknown argument: $1" >&2; usage ;;
	esac
done

case "$cmd" in
probe-other)
	if [ -z "${TARGET:-}" ] || [ -z "${ENDPOINTS:-}" ]; then usage; fi
	args=()
	for e in $ENDPOINTS; do args+=(--endpoint "$TARGET:$e"); done
	exec "$PY" -I "$CORE" probe --vantage other_host "${args[@]}"
	;;
endpoints | check) ;;
*) usage ;;
esac

command -v jq >/dev/null || die "jq not found"
"$DOCKER" inspect "$CONTAINER" >/dev/null 2>&1 || die "container $CONTAINER not found"
INSPECT=$("$DOCKER" inspect "$CONTAINER")
[ "$(jq -r '.[0].State.Running' <<<"$INSPECT")" = true ] || die "container $CONTAINER not running"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [ -n "$CFG" ]; then
	cp "$CFG" "$work/postfiatd.cfg"
else
	cfgpath=$(jq -r '.[0].Args as $a | ($a | index("--conf")) as $i | if $i then $a[$i+1] else "/etc/postfiatd/postfiatd.cfg" end' <<<"$INSPECT")
	"$DOCKER" exec "$CONTAINER" cat "$cfgpath" >"$work/postfiatd.cfg" 2>/dev/null || die "cannot read $cfgpath in $CONTAINER"
fi
PORTS=$("$PY" -I "$CORE" ports "$work/postfiatd.cfg") || die "cannot parse postfiatd.cfg"
[ "$(jq length <<<"$PORTS")" -gt 0 ] || die "no RPC/WS ports in [server]"
HOST_EPS=$(host_endpoints "$INSPECT" "$PORTS")
if [ "$cmd" = endpoints ]; then
	echo "$HOST_EPS"
	exit 0
fi

IMAGE=$(jq -r '.[0].Config.Image' <<<"$INSPECT")
NETS=$(jq -r '.[0].NetworkSettings.Networks | keys[]' <<<"$INSPECT")
[ -n "$NETS" ] || die "container has no Docker network"
R="$work/results.jsonl"
: >"$R"
{
	echo "# pft-rpcauthz check $(date -u +%FT%TZ) container=$CONTAINER image=$IMAGE policy=$(basename "$POLICY")"
	echo "# cfg ports: $(jq -c '[.[] | {name, port, ip, protocols, admin}]' <<<"$PORTS")"
	echo "# node networks: $(echo "$NETS" | tr '\n' ' ')"
	echo "# host endpoints: $HOST_EPS"
} >"$work/header"

# 1 host loopback
args=()
for e in $HOST_EPS; do args+=(--endpoint "127.0.0.1:$e"); done
"$PY" -I "$CORE" probe --vantage host_loopback "${args[@]}" >>"$R" || die "host_loopback probe failed"
# 2 node network(s)
for n in $NETS; do
	# shellcheck disable=SC2046 # endpoint list is space-separated by design
	probe_in_container node_net "$n" "$IMAGE" $(container_endpoints "$INSPECT" "$PORTS" "$n") >>"$R" \
		|| die "node_net probe container on $n failed"
done
# 3 default bridge -> every container IP
# shellcheck disable=SC2046
probe_in_container default_bridge bridge "$IMAGE" $(container_endpoints "$INSPECT" "$PORTS" "") >>"$R" \
	|| die "default_bridge probe container failed"
# 4 other host
if [ -n "$OTHER_EXEC" ]; then
	[ -n "$SELF_ADDR" ] || die "--other-exec needs --self-addr"
	oargs=()
	for e in $HOST_EPS; do oargs+=(--endpoint "$SELF_ADDR:$e"); done
	# shellcheck disable=SC2086 # OTHER_EXEC is a command prefix such as "ssh relay"
	$OTHER_EXEC python3 -I - probe --vantage other_host "${oargs[@]}" <"$CORE" >>"$R" || die "other_host probe failed"
elif [ -n "$OTHER_RESULTS" ]; then
	[ -s "$OTHER_RESULTS" ] || die "--other-results $OTHER_RESULTS empty"
	jq -c 'select(.vantage == "other_host")' "$OTHER_RESULTS" >>"$R" || die "bad --other-results"
fi
[ -n "$KEEP" ] && { mkdir -p "$KEEP"; cp "$R" "$work/postfiatd.cfg" "$KEEP/"; }

set +e
EV=$("$PY" -I "$CORE" evaluate --policy "$POLICY" --cfg "$work/postfiatd.cfg" --results "$R")
rc=$?
set -e
if [ "$rc" -gt 2 ] || [ -z "$EV" ]; then die "evaluate failed (rc=$rc)"; fi
if [ "$JSON" = 1 ]; then
	jq -c --slurpfile r "$R" '. + {results: $r}' <<<"$EV"
	exit "$rc"
fi
cat "$work/header"
echo "# matrix (vantage port/scheme: method=outcome)"
jq -r -s 'group_by([.vantage, .port, .scheme])[] | "\(.[0].vantage) \(.[0].port)/\(.[0].scheme): " +
	(map("\(.method)=\(.outcome)") | join(" "))' "$R"
jq -r '.findings[] | if .kind == "static" then "FINDING static \(.port): \(.detail)"
	else "FINDING \(.vantage) \(.port)/\(.scheme) \(.method) (\(.class)): expected \(.expected), got \(.got)" end' <<<"$EV"
jq -r '.errors[] | "ERROR \(.vantage // "-") \(.port // "-") \(.method // "-"): \(.detail)"' <<<"$EV"
echo "RESULT probes=$(jq .probes <<<"$EV") findings=$(jq '.findings | length' <<<"$EV") errors=$(jq '.errors | length' <<<"$EV") -> exit $rc"
exit "$rc"
