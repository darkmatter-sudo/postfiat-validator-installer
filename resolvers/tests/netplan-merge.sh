#!/usr/bin/env bash
# Offline proof (no host change): a later netplan file APPENDS nameservers to the cloud-init list instead of replacing
# it, so a netplan override cannot drop the provider resolvers; pft-resolvers therefore resets them with a networkd
# drop-in (DNS= empty) on netplan's generated unit. Uses `netplan generate --root-dir` on a scratch tree with
# documentation addresses (192.0.2.0/24) for the provider resolvers.
# Usage: bash resolvers/tests/netplan-merge.sh   exit 0 = appended (6 DNS= values), as the design assumes
set -uo pipefail
umask 022
W="$(mktemp -d -p "${TEST_TMPDIR:-$HOME/.cache}" rs-netplan.XXXXXX)" || exit 2
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc/netplan"
cat > "$W/etc/netplan/50-cloud-init.yaml" <<'Y'
network:
  version: 2
  ethernets:
    eth0:
      match:
        macaddress: "02:00:00:00:00:01"
      addresses: ["203.0.113.10/24"]
      nameservers:
        addresses: [192.0.2.53, 192.0.2.54]
        search: []
      set-name: "eth0"
Y
cat > "$W/etc/netplan/90-pft-resolvers.yaml" <<'Y'
network:
  version: 2
  ethernets:
    eth0:
      nameservers:
        addresses: [9.9.9.9, 149.112.112.112, 1.1.1.1, 1.0.0.1]
Y
chmod 600 "$W"/etc/netplan/*.yaml
echo "netplan: $(dpkg-query -W -f '${Version}' netplan.io 2>/dev/null)"
netplan generate --root-dir "$W" || { echo "netplan generate failed"; exit 2; }
f="$W/run/systemd/network/10-netplan-eth0.network"
echo "--- generated 10-netplan-eth0.network [Network] DNS lines:"; grep -n '^DNS=' "$f"
n="$(grep -c '^DNS=' "$f")"
if [ "$n" = 6 ] && grep -qx 'DNS=192.0.2.53' "$f"; then echo "RESULT: APPENDED - $n DNS= values, provider resolvers kept"; exit 0; fi
echo "RESULT: UNEXPECTED - $n DNS= values"; exit 1
