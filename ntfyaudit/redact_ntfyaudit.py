#!/usr/bin/python3 -I
"""redact_ntfyaudit: find and redact sensitive text in outbound ntfy payload fields (stdlib only).

One module serves three users, so the audit and the fix can never disagree:
  classify_ntfyaudit.py   detect() over captured payloads -> findings (the audit)
  alerts/ntfy_bridge.py   redact() on title and body before the POST (Alertmanager pages)
  quiet-alerts/pft-push   `redact_ntfyaudit.py --field NAME` as a stdin filter before curl (script pages, digest)

Classes (CLASSES below):
  ipv4-public     an IPv4 address outside 0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12, 192.168/16, 224/3.
                  Documentation ranges (192.0.2/24, 198.51.100/24, 203.0.113/24) count as public, so tests never
                  need a real address.
  ipv6-public     an IPv6 address other than ::, ::1, fe80::/10, fc00::/7, ff00::/8 (2001:db8::/32 counts).
  hostname        a host name from the context (both hosts' short and full names), whole word, any case.
  username        a local login name from the context (uid >= 1000 with a login shell, either host), whole
                  word, case-sensitive ("Ubuntu 22.04" is not the user ubuntu).
  home-path       a path under /home/ or /root.
  version-advisory a package or kernel version within 60 characters of a CVE-/USN- id in the same field.
  container-id    a 64-character lowercase hex string (Docker container/image ids and sha256 digests).
  token           ntfy access tokens (tk_...), `Bearer X`, KEY=VALUE / KEY: VALUE where KEY names a
                  token/secret/password/seed/key, XRPL family seeds (s + 28 base58), and every literal secret in the
                  context (the ntfy topics and tokens the senders use).
Context: JSON {"hostnames": [...], "usernames": [...], "secrets": [...]} from --context FILE or the file named by
NTFYAUDIT_CONTEXT (default /etc/pft-ntfyaudit/context.json; absent -> pattern classes only), plus any literal secrets
in NTFYAUDIT_SECRETS (newline-separated; the senders pass their own topic this way).

CLI (filter): redact_ntfyaudit.py [--context FILE] --field NAME     stdin -> stdout, redacted; exit 0, or 2 on a
usage/context error (pft-push then sends a fixed placeholder, never the raw text).
"""

import ipaddress
import json
import os
import re
import sys

CLASSES = (
    "ipv4-public",
    "ipv6-public",
    "hostname",
    "username",
    "home-path",
    "version-advisory",
    "container-id",
    "token",
)
DEFAULT_CONTEXT = "/etc/pft-ntfyaudit/context.json"
NON_PUBLIC_V4 = [
    ipaddress.ip_network(n)
    for n in (
        "0.0.0.0/8",
        "10.0.0.0/8",
        "100.64.0.0/10",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "224.0.0.0/3",
    )
]
NON_PUBLIC_V6 = [ipaddress.ip_network(n) for n in ("::/128", "::1/128", "fe80::/10", "fc00::/7", "ff00::/8")]
RE_V4 = re.compile(r"(?<![\w.])(\d{1,3}(?:\.\d{1,3}){3})(?![\w]|\.\d)")
RE_V6 = re.compile(r"(?<![\w:.])((?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4})(?![\w:])")
RE_HOME = re.compile(r"(?<![\w.-])(/home/[^\s'\"<>|;,)]+|/root(?=[/\s'\"<>|;,)]|$)[^\s'\"<>|;,)]*)")
RE_ADVISORY = re.compile(r"\b(?:CVE-\d{4}-\d{4,}|USN-\d{3,5}-\d{1,2})\b")
RE_VERSION = re.compile(
    r"(?<![\w.:-])(\d+:)?\d+\.\d+(?:\.\d+)*(?:[-+~][0-9A-Za-z.+~]*[0-9A-Za-z])*(?![\w.])"
)  # 5.15.0-204-generic, 2.35-0ubuntu3.8, 1:9.18.30-0ubuntu0.22.04.2
RE_HEX64 = re.compile(r"(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])")
RE_TOKEN = [
    re.compile(r"\btk_[0-9A-Za-z]{20,}\b"),
    re.compile(r"(?i)\bbearer\s+(?!<redacted:)([^\s'\"]{8,})"),  # (?!<redacted:): redact() output is a fixed point
    re.compile(
        r"(?i)\b[\w-]*(?:token|secret|passw(?:or)?d|passphrase|seed|api[_-]?key)[\w-]*\s*[=:]\s*(?!<redacted:)"
        r"([^\s'\"&|;,]{6,})"
    ),
    re.compile(r"(?<![\w])s[1-9A-HJ-NP-Za-km-z]{28}(?![\w])"),
]
ADVISORY_WINDOW = 60


class ContextError(Exception):
    pass


def load_context(path=None, env=None):
    """{'hostnames': [...], 'usernames': [...], 'secrets': [...]}; missing default file -> empty lists."""
    env = os.environ if env is None else env
    explicit = path or env.get("NTFYAUDIT_CONTEXT")
    path = explicit or DEFAULT_CONTEXT
    ctx = {"hostnames": [], "usernames": [], "secrets": []}
    if os.path.exists(path):
        try:
            with open(path) as f:
                raw = json.load(f)
        except (OSError, ValueError) as e:
            raise ContextError(f"context {path}: {type(e).__name__}: {e}") from e
        if not isinstance(raw, dict):
            raise ContextError(f"context {path}: not a JSON object")
        for k in ctx:
            v = raw.get(k, [])
            if not isinstance(v, list) or not all(isinstance(x, str) for x in v):
                raise ContextError(f"context {path}: {k} must be a list of strings")
            ctx[k] = [x for x in v if x.strip()]
    elif explicit:
        raise ContextError(f"context {path}: not found")
    ctx["secrets"] += [s for s in env.get("NTFYAUDIT_SECRETS", "").splitlines() if s.strip()]
    return ctx


def _v4_public(s):
    try:
        a = ipaddress.IPv4Address(s)
    except ValueError:
        return False
    return not any(a in n for n in NON_PUBLIC_V4)


def _v6_public(s):
    if s.count(":") < 2 or not re.search(r"[0-9A-Fa-f]", s):
        return False
    try:
        a = ipaddress.IPv6Address(s)
    except ValueError:
        return False
    return not any(a in n for n in NON_PUBLIC_V6)


def _words(text, names, flags=0):
    out = []
    for name in sorted(set(names), key=len, reverse=True):
        for m in re.finditer(rf"(?<![\w.-]){re.escape(name)}(?![\w-])", text, flags):
            out.append((m.start(), m.end()))
    return out


def detect(text, ctx=None):
    """[(class, start, end)] for every match, sorted; overlapping matches are all reported."""
    ctx = ctx or {"hostnames": [], "usernames": [], "secrets": []}
    hits = []
    for m in RE_V4.finditer(text):
        if _v4_public(m.group(1)):
            hits.append(("ipv4-public", m.start(1), m.end(1)))
    for m in RE_V6.finditer(text):
        if _v6_public(m.group(1)):
            hits.append(("ipv6-public", m.start(1), m.end(1)))
    hits += [("hostname", a, b) for a, b in _words(text, ctx["hostnames"], re.IGNORECASE)]  # DNS: any case
    hits += [("username", a, b) for a, b in _words(text, ctx["usernames"])]  # login names are case-sensitive
    for m in RE_HOME.finditer(text):
        hits.append(("home-path", m.start(1), m.end(1)))
    adv = [(m.start(), m.end()) for m in RE_ADVISORY.finditer(text)]
    if adv:
        for m in RE_VERSION.finditer(text):
            near = any(m.start() < b + ADVISORY_WINDOW and a - ADVISORY_WINDOW < m.end() for a, b in adv)
            inside = any(a <= m.start() < b for a, b in adv)  # the digits inside CVE-2024-1234 are not a version
            if near and not inside:
                hits.append(("version-advisory", m.start(), m.end()))
    for m in RE_HEX64.finditer(text):
        hits.append(("container-id", m.start(), m.end()))
    for rx in RE_TOKEN:
        for m in rx.finditer(text):
            g = 1 if rx.groups else 0
            hits.append(("token", m.start(g), m.end(g)))
    for s in set(ctx["secrets"]):
        for m in re.finditer(re.escape(s), text):
            hits.append(("token", m.start(), m.end()))
    return sorted(set(hits), key=lambda h: (h[1], -h[2], h[0]))


def redact(text, ctx=None):
    """text with every detected span replaced by <redacted:CLASS> (overlaps merged, first class by position)."""
    spans = []
    for cls, a, b in detect(text, ctx):
        if spans and a < spans[-1][2]:
            if b > spans[-1][2]:
                spans[-1] = (spans[-1][0], spans[-1][1], b)
            continue
        spans.append((cls, a, b))
    out, pos = [], 0
    for cls, a, b in spans:
        out.append(text[pos:a])
        out.append(f"<redacted:{cls}>")
        pos = b
    out.append(text[pos:])
    return "".join(out)


def mask(s):
    """Shape of a match for reports: first and last character kept, the rest as '*' (at most 12 shown)."""
    if len(s) <= 2:
        return "*" * len(s)
    return s[0] + "*" * min(len(s) - 2, 10) + s[-1]


def main(argv):
    ctx_path, field = None, None
    args = list(argv)
    while args:
        a = args.pop(0)
        if a == "--context" and args:
            ctx_path = args.pop(0)
        elif a == "--field" and args:
            field = args.pop(0)
        else:
            print(f"redact_ntfyaudit: usage error at {a!r}", file=sys.stderr)
            return 2
    if field is None:
        print("redact_ntfyaudit: --field NAME is required", file=sys.stderr)
        return 2
    try:
        ctx = load_context(ctx_path)
    except ContextError as e:
        print(f"redact_ntfyaudit: {e}", file=sys.stderr)
        return 2
    sys.stdout.write(redact(sys.stdin.read(), ctx))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
