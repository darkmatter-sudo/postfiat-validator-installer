#!/usr/bin/env python3
"""Turn `iptables-save -c -t filter` output into a publishable fixture: keep only the *filter table, its chain
declarations of the chains limitwatch reads, their --dport 2559 rules (DOCKER, DOCKER-USER, ufw[6]-user-input) and
the ufw[6]-user-limit[-accept] rules; nothing about any other port or chain. Replace every non-private IPv4 address with 192.0.2.1, every IPv6 address that is not
a mask/loopback/link-local with 2001:db8::1, and Docker bridge names with br-0. Usage: redact_fixture.py < IN > OUT
"""

import ipaddress
import re
import sys

KEEP = re.compile(
    r"^\[\d+:\d+\] -A ((DOCKER|DOCKER-USER|ufw6?-user-input) .*--dport 2559 |ufw6?-user-limit(-accept)? )"
)
CHAINS = re.compile(r"^:(INPUT|FORWARD|OUTPUT|DOCKER|DOCKER-USER|ufw6?-user-(input|limit|limit-accept)) ")
V4 = re.compile(r"\b\d{1,3}(?:\.\d{1,3}){3}\b")
V6 = re.compile(r"(?<![\w:])(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}(?![\w:])")


def v4(m):
    try:
        a = ipaddress.ip_address(m.group(0))
    except ValueError:
        return m.group(0)
    return (
        m.group(0) if (a.is_private or a.is_loopback or a.is_unspecified or str(a).startswith("255.")) else "192.0.2.1"
    )


def v6(m):
    s = m.group(0)
    if s.startswith("ffff:") or s in ("::", "::1") or s.lower().startswith("fe80"):
        return s
    return "2001:db8::1"


out, keep = [], False
for line in sys.stdin.read().splitlines():
    if line.startswith("*"):
        keep = line == "*filter"
        if keep:
            out.append(line)
        continue
    if not keep:
        continue
    if CHAINS.match(line) or line == "COMMIT" or KEEP.match(line):
        out.append(V6.sub(v6, V4.sub(v4, re.sub(r"br-[0-9a-f]{12}", "br-0", line))))
print("\n".join(out))
