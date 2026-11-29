#!/usr/bin/env python3
"""pft-pubscan: read-only pre-publish leak scanner for Post Fiat node operators.

Scans files, a staged git diff (pre-commit hook) or, opt-in, a repository's history for values that should
not be published: public IP addresses, this host's names and user names, /home paths, ntfy topics,
[validator_token] blocks, seed / secret-key shapes, non-UTC timestamps and redaction padding that leaks the
length of a hidden value.

Findings name only the rule, the file and the line, plus a fingerprint: an HMAC-SHA256 of the matched value
keyed with this host's /etc/machine-id. The matched value itself is never printed. Python 3 standard library
only; nothing is written, no network traffic.
"""

from __future__ import annotations

import argparse
import configparser
import fnmatch
import getpass
import hashlib
import hmac
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
from collections import Counter
from dataclasses import dataclass, field
from pathlib import Path

VERSION = "1.0.0"

RULES = {
    "public-ip": "globally routable IPv4 address or IPv6 address in 2000::/3",
    "host-name": "a configured or auto-derived host name (short name or FQDN)",
    "user-name": "a configured or auto-derived login name as a whole word",
    "home-path": "a /home/<name> or /Users/<name> path with a real-looking name",
    "ntfy": "an ntfy URL with a concrete topic, or a configured ntfy topic anywhere",
    "validator-token": "a [validator_token] or [validation_seed] section followed by a value line",
    "secret-key": "checksum-valid seed, private-key field, PEM private key, GitHub or ntfy access token",
    "utc-offset": "a timestamp with a non-zero UTC offset or a non-UTC zone abbreviation",
    "redaction-padding": "rows where the same placeholder is followed by different padding (leaks hidden length)",
}

DEFAULT_TZ_ABBREVS = (
    "CET CEST BST EET EEST WET WEST MSK IST JST KST AEST AEDT ACST AWST NZST NZDT "
    "PST PDT MST MDT CST CDT EST EDT AKST AKDT HST HKT SGT"
)
DEFAULT_PLACEHOLDERS = r"<redacted[^>\s]*>|<accepted-risk>|<hidden>"
DEFAULT_HOME_ALLOW = "user username example you me operator name"
DEFAULT_NTFY_ALLOW = "docs app"
GENERIC_USERS = {"root", "ubuntu", "admin", "user", "nobody", "postfiat", "runner", "debian"}
SKIP_DIRS = {".git", ".pytest_cache", "__pycache__", ".ruff_cache", ".venv", ".mypy_cache"}
ALLOW_PRAGMA = re.compile(r"pubscan:allow(?:=([a-z,-]+))?")

RIPPLE_ALPHABET = "rpshnaf39wBUDNEGHJKLM4PQRST7VWXYZ2bcdeCg65jkm8oFqi1tuvAxyz"
B58_INDEX = {c: i for i, c in enumerate(RIPPLE_ALPHABET)}

IPV4_RE = re.compile(r"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?!\d)(?!\.\d)")
IPV6_RE = re.compile(r"(?<![0-9A-Fa-f:.])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Fa-f:])")
TOKEN_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
TOPIC_TOKEN_RE = re.compile(r"[A-Za-z0-9_-]+")
HOME_RE = re.compile(r"(?<![A-Za-z0-9_])/(?:home|Users)/([A-Za-z0-9._-]+)")
NTFY_URL_RE = re.compile(r"https?://(?P<host>[A-Za-z0-9.-]+)(?::\d+)?/(?P<topic>[A-Za-z0-9_-]{1,64})(?![A-Za-z0-9_-])")
SECTION_RE = re.compile(r"^\s*\[(?P<name>[A-Za-z0-9_]+)\]\s*$")
TOKEN_VALUE_RE = re.compile(r"^\s*[A-Za-z0-9+/=]{20,}\s*$")
SEED_RE = re.compile(r"(?<![A-Za-z0-9])s[" + RIPPLE_ALPHABET + r"]{24,34}(?![A-Za-z0-9])")
FIELD_RE = re.compile(
    r"""["']?(?:master_seed(?:_hex)?|validation_seed|secret_key|private_key|validation_private_key|"""
    r"""seed|secret)["']?\s*[:=]\s*["']?(?P<v>[A-Za-z0-9+/=_-]{16,})"""
)
PEM_RE = re.compile(r"-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED )?PRIVATE KEY-----")
GH_TOKEN_RE = re.compile(r"(?<![A-Za-z0-9_])(?:gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,})")
NTFY_TOKEN_RE = re.compile(r"(?<![A-Za-z0-9_])tk_[a-z0-9]{29}(?![A-Za-z0-9_])")
ISO_OFFSET_RE = re.compile(
    r"\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(?::\d{2}(?:[.,]\d+)?)?\s?(?P<off>[+-]\d{2}:?\d{2})(?![\d:])"
)
CLOCK_OFFSET_RE = re.compile(r"\b\d{2}:\d{2}:\d{2}(?:\.\d+)?\s(?:\d{4}\s)?(?P<off>[+-]\d{4})(?!\d)")


class UsageError(Exception):
    pass


@dataclass
class Finding:
    rule: str
    path: str
    line: int
    fp: str
    commit: str = ""

    def key(self):
        return (self.commit, self.path, self.line, self.rule, self.fp)


@dataclass
class Config:
    rules: set = field(default_factory=lambda: set(RULES))
    skip_paths: list = field(default_factory=list)
    max_bytes: int = 5_000_000
    allow_nets: list = field(default_factory=list)
    allow_hashes: set = field(default_factory=set)
    allow_sha256: set = field(default_factory=set)
    path_rules: list = field(default_factory=list)
    home_allow: set = field(default_factory=lambda: set(DEFAULT_HOME_ALLOW.split()))
    ntfy_allow: set = field(default_factory=lambda: set(DEFAULT_NTFY_ALLOW.split()))
    ntfy_hosts: set = field(default_factory=lambda: {"ntfy.sh"})
    host_hashes: set = field(default_factory=set)
    user_hashes: set = field(default_factory=set)
    topic_hashes: set = field(default_factory=set)
    topic_env_files: list = field(default_factory=list)
    auto: bool = True
    tz_abbrevs: str = DEFAULT_TZ_ABBREVS
    placeholders: str = DEFAULT_PLACEHOLDERS
    padding_window: int = 20


class Scanner:
    def __init__(self, cfg: Config, key: bytes):
        self.cfg = cfg
        self.key = key
        self._mac = hmac.new(key, digestmod=hashlib.sha256)
        self._fp_cache = {}
        self.tz_re = re.compile(
            r"\b\d{1,2}:\d{2}(?::\d{2})?(?:\.\d+)?\s?(?P<tz>" + "|".join(cfg.tz_abbrevs.split()) + r")\b"
        )
        self.ph_re = re.compile(r"(?P<ph>" + cfg.placeholders + r")(?P<pad> {2,})(?=\S)")

    # -- helpers -------------------------------------------------------------------------------------------
    def fp(self, value: str) -> str:
        h = self._fp_cache.get(value)
        if h is None:
            mac = self._mac.copy()
            mac.update(value.encode("utf-8", "surrogateescape"))
            h = self._fp_cache[value] = mac.hexdigest()
        return h

    def allowed_value(self, value: str) -> bool:
        if self.fp(value) in self.cfg.allow_hashes or self.fp(value.lower()) in self.cfg.allow_hashes:
            return True
        return hashlib.sha256(value.encode("utf-8", "surrogateescape")).hexdigest() in self.cfg.allow_sha256

    def allowed_path(self, path: str, rule: str) -> bool:
        return any(rule in rules and fnmatch.fnmatch(path, g) for g, rules in self.cfg.path_rules)

    def allowed_ip(self, ip) -> bool:
        return any(ip.version == n.version and ip in n for n in self.cfg.allow_nets)

    # -- per-line rules: yield (rule, value) -----------------------------------------------------------------
    def rule_public_ip(self, text):
        for m in IPV4_RE.finditer(text):
            try:
                ip = ipaddress.IPv4Address(m.group(0))
            except ValueError:
                continue
            if version_context(text, m.start(), m.end()):
                continue
            if ip.is_global and not ip.is_multicast and not ip.is_reserved and not self.allowed_ip(ip):
                yield "public-ip", str(ip)
        if ":" not in text:
            return
        for m in IPV6_RE.finditer(text):
            cand = m.group(0)
            if sum(1 for g in cand.split(":") if g) < 2:
                continue
            try:
                ip = ipaddress.IPv6Address(cand)
            except ValueError:
                continue
            if ip in ipaddress.IPv6Network("2000::/3") and ip.is_global and not self.allowed_ip(ip):
                yield "public-ip", str(ip)

    def rule_names(self, text):
        hosts, users = self.cfg.host_hashes, self.cfg.user_hashes
        if not hosts and not users:
            return
        for m in TOKEN_RE.finditer(text):
            tok = m.group(0).rstrip(".-").lower()
            cands = {tok}
            parts = tok.split(".")
            cands.update(".".join(parts[:i]) for i in range(1, len(parts)))
            for c in cands:
                h = self.fp(c)
                if h in hosts:
                    yield "host-name", c
                elif h in users:
                    yield "user-name", c

    def rule_home(self, text):
        for m in HOME_RE.finditer(text):
            name = m.group(1).rstrip(".")
            if name and not any(fnmatch.fnmatch(name.lower(), a) for a in self.cfg.home_allow):
                yield "home-path", name

    def rule_ntfy(self, text):
        for m in NTFY_URL_RE.finditer(text):
            if m.group("host").lower() in self.cfg.ntfy_hosts and m.group("topic").lower() not in self.cfg.ntfy_allow:
                yield "ntfy", m.group("topic")
        if self.cfg.topic_hashes:
            for m in TOPIC_TOKEN_RE.finditer(text):
                if self.fp(m.group(0)) in self.cfg.topic_hashes:
                    yield "ntfy", m.group(0)

    def rule_secret(self, text):
        for m in SEED_RE.finditer(text):
            if is_seed(m.group(0)):
                yield "secret-key", m.group(0)
        for m in FIELD_RE.finditer(text):
            v = m.group("v")
            hexlike = re.fullmatch(r"[A-Fa-f0-9]{32,}", v) is not None
            mixed = len(v) >= 20 and re.search(r"\d", v) and re.search(r"[a-z]", v) and re.search(r"[A-Z]", v)
            if hexlike or mixed:
                yield "secret-key", v
        for rx in (PEM_RE, GH_TOKEN_RE, NTFY_TOKEN_RE):
            for m in rx.finditer(text):
                yield "secret-key", m.group(0)

    def rule_offset(self, text):
        for rx in (ISO_OFFSET_RE, CLOCK_OFFSET_RE):
            for m in rx.finditer(text):
                if real_offset(m.group(0), m.group("off")):
                    yield "utc-offset", m.group("off")
        for m in self.tz_re.finditer(text):
            yield "utc-offset", m.group("tz")

    LINE_RULES = (
        ("public-ip", "rule_public_ip"),
        ("host-name", "rule_names"),
        ("user-name", "rule_names"),
        ("home-path", "rule_home"),
        ("ntfy", "rule_ntfy"),
        ("secret-key", "rule_secret"),
        ("utc-offset", "rule_offset"),
    )

    # -- scanning ------------------------------------------------------------------------------------------
    def scan_lines(self, path: str, lines, commit: str = ""):
        """lines: list of (lineno, text). Returns sorted, de-duplicated findings."""
        out = {}
        enabled = self.cfg.rules

        def add(rule, lineno, value, text):
            if rule not in enabled or pragma_allows(text, rule) or self.allowed_path(path, rule):
                return
            if self.allowed_value(value):
                return
            f = Finding(rule, path, lineno, self.fp(value)[:12], commit)
            out[f.key()] = f

        methods = []
        for rule, meth in self.LINE_RULES:
            if rule in enabled and meth not in methods:
                methods.append(meth)
        for lineno, text in lines:
            for meth in methods:
                for rule, value in getattr(self, meth)(text):
                    add(rule, lineno, value, text)
        if "validator-token" in enabled:
            for lineno, value, text in token_blocks(lines):
                add("validator-token", lineno, value, text)
        if "redaction-padding" in enabled:
            for lineno, value, text in self.padding_leaks(lines):
                add("redaction-padding", lineno, value, text)
        return sorted(out.values(), key=lambda f: (f.line, f.rule, f.fp))

    def padding_leaks(self, lines):
        groups = {}
        for lineno, text in lines:
            for m in self.ph_re.finditer(text):
                groups.setdefault((m.group("ph"), m.start()), []).append((lineno, len(m.group("pad")), text))
        for (ph, _col), rows in groups.items():
            block = []
            for row in rows + [None]:
                if row is not None and (not block or row[0] - block[-1][0] <= self.cfg.padding_window):
                    block.append(row)
                    continue
                if len({r[1] for r in block}) > 1:
                    for lineno, pad, text in block:
                        yield lineno, f"{ph}+{pad}", text
                block = [row] if row is not None else []

    def skipped(self, rel: str) -> bool:
        return any(fnmatch.fnmatch(rel, g) for g in self.cfg.skip_paths)


VERSION_BEFORE = re.compile(r"(?:[_~+-]|\d:|\b(?:CIS|[Ss]ection|v|version)\s?)$")
VERSION_AFTER = re.compile(r"^(?:[-+~_]|\.\w)")


def version_context(text: str, start: int, end: int) -> bool:
    """Dotted quads that are package versions (lib_6.9.7.1-2, 8:6.9.11.60+dfsg) or section ids (CIS 1.1.1.1)."""
    return bool(VERSION_BEFORE.search(text[max(0, start - 8) : start]) or VERSION_AFTER.match(text[end : end + 2]))


def real_offset(stamp: str, off: str) -> bool:
    """A non-zero, valid UTC offset (hours <= 14, minutes 00/30/45); 'HH:MM-HH:MM' ranges are not offsets."""
    digits = off.replace(":", "")
    hh, mm = int(digits[1:3]), int(digits[3:5])
    if (hh, mm) == (0, 0) or hh > 14 or mm not in (0, 30, 45):
        return False
    time_part = stamp[: len(stamp) - len(off)].rstrip()
    is_range = off[0] == "-" and ":" in off and re.search(r"[T ]\d{2}:\d{2}$", time_part) is not None
    return not is_range


def pragma_allows(text: str, rule: str) -> bool:
    for m in ALLOW_PRAGMA.finditer(text):
        if m.group(1) is None or rule in m.group(1).split(","):
            return True
    return False


def token_blocks(lines):
    """[validator_token]/[validation_seed] followed by a base64-looking value line (in the same block)."""
    in_sec = None
    for lineno, text in lines:
        m = SECTION_RE.match(text)
        if m:
            in_sec = m.group("name") if m.group("name") in ("validator_token", "validation_seed") else None
            continue
        if in_sec and TOKEN_VALUE_RE.match(text):
            yield lineno, text.strip(), text
            in_sec = None
        elif in_sec and text.strip() and not text.lstrip().startswith(("#", ";")):
            in_sec = None


def b58decode(s: str):
    n = 0
    for c in s:
        if c not in B58_INDEX:
            return None
        n = n * 58 + B58_INDEX[c]
    raw = n.to_bytes((n.bit_length() + 7) // 8, "big") if n else b""
    pad = len(s) - len(s.lstrip(RIPPLE_ALPHABET[0]))
    return b"\x00" * pad + raw


def is_seed(s: str) -> bool:
    """XRPL-family seed: secp256k1 (0x21 + 16 bytes) or ed25519 (01 e1 4b + 16 bytes) with a valid checksum."""
    raw = b58decode(s)
    if raw is None or len(raw) < 5:
        return False
    body, chk = raw[:-4], raw[-4:]
    if hashlib.sha256(hashlib.sha256(body).digest()).digest()[:4] != chk:
        return False
    return (len(body) == 17 and body[0] == 0x21) or (len(body) == 19 and body[:3] == b"\x01\xe1\x4b")


def b58encode_check(body: bytes) -> str:
    """Used by the tests to plant fake (never-funded) seeds without committing one."""
    data = body + hashlib.sha256(hashlib.sha256(body).digest()).digest()[:4]
    n = int.from_bytes(data, "big")
    out = ""
    while n:
        n, r = divmod(n, 58)
        out = RIPPLE_ALPHABET[r] + out
    return RIPPLE_ALPHABET[0] * (len(data) - len(data.lstrip(b"\x00"))) + out


# -- config ------------------------------------------------------------------------------------------------
def words(s: str):
    return [w for w in re.split(r"[\s,]+", s or "") if w]


def hash_entries(sc_key: bytes, entries, lower: bool):
    out = set()
    for e in entries:
        if e.startswith("hmac:"):
            out.add(e[5:].lower())
        else:
            v = e.lower() if lower else e
            out.add(hmac.new(sc_key, v.encode(), hashlib.sha256).hexdigest())
    return out


def read_env_topics(path: str):
    vals = []
    try:
        text = Path(path).read_text(errors="replace")
    except OSError:
        return vals
    for line in text.splitlines():
        m = re.match(r"\s*(?:export\s+)?[A-Z0-9_]*TOPIC[A-Z0-9_]*\s*=\s*[\"']?([A-Za-z0-9_-]{1,64})", line)
        if m:
            vals.append(m.group(1))
    return vals


def load_config(paths, key: bytes, auto: bool | None) -> Config:
    cfg = Config()
    cp = configparser.ConfigParser(interpolation=None, delimiters=("=",))
    cp.optionxform = str
    for p in paths:
        try:
            with open(p, encoding="utf-8") as fh:
                cp.read_file(fh, source=p)
        except OSError as e:
            raise UsageError(f"cannot read config {p}: {e.strerror}") from e
        except configparser.Error as e:
            raise UsageError(f"bad config {p}: {e}") from e
    g = cp["pubscan"] if cp.has_section("pubscan") else {}
    a = cp["allow"] if cp.has_section("allow") else {}
    h = cp["host"] if cp.has_section("host") else {}
    if g.get("rules", "all").strip() != "all":
        sel = set(words(g.get("rules")))
        bad = sel - set(RULES)
        if bad:
            raise UsageError(f"unknown rule(s) in config: {' '.join(sorted(bad))}")
        cfg.rules = sel
    cfg.skip_paths = words(g.get("skip_paths", ""))
    cfg.max_bytes = int(g.get("max_bytes", cfg.max_bytes))
    cfg.padding_window = int(g.get("padding_window", cfg.padding_window))
    cfg.tz_abbrevs = g.get("tz_abbrevs", cfg.tz_abbrevs)
    cfg.placeholders = g.get("placeholders", cfg.placeholders)
    try:
        cfg.allow_nets = [ipaddress.ip_network(n, strict=False) for n in words(a.get("ips", ""))]
    except ValueError as e:
        raise UsageError(f"bad [allow] ips entry: {e}") from e
    vals = words(a.get("values", ""))
    cfg.allow_sha256 = {v[7:].lower() for v in vals if v.startswith("sha256:")}
    cfg.allow_hashes = hash_entries(key, [v for v in vals if not v.startswith("sha256:")], lower=False)
    if cp.has_section("allow-paths"):
        for glob, rules in cp.items("allow-paths"):
            sel = set(words(rules))
            if sel - set(RULES):
                raise UsageError(f"unknown rule(s) in [allow-paths] {glob}: {' '.join(sorted(sel - set(RULES)))}")
            cfg.path_rules.append((glob, sel))
    cfg.home_allow |= {w.lower() for w in words(a.get("home_users", ""))}
    cfg.ntfy_allow |= {w.lower() for w in words(a.get("ntfy_topics", ""))}
    cfg.ntfy_hosts |= {w.lower() for w in words(h.get("ntfy_hosts", ""))}
    cfg.host_hashes = hash_entries(key, words(h.get("hostnames", "")), lower=True)
    cfg.user_hashes = hash_entries(key, words(h.get("usernames", "")), lower=True)
    cfg.topic_env_files = words(h.get("topic_env_files", ""))
    topics = words(h.get("topics", ""))
    cfg.auto = (h.get("auto", "yes").strip().lower() in ("yes", "true", "1")) if auto is None else auto
    if cfg.auto:
        names = {socket.gethostname()}
        fq = socket.getfqdn()
        if "." in fq:
            names.add(fq)
        names = {n for n in names if n and n.lower() not in ("localhost", "localhost.localdomain")}
        names |= {n.split(".")[0] for n in names}
        cfg.host_hashes |= hash_entries(key, names, lower=True)
        users = {getpass.getuser(), os.environ.get("SUDO_USER", "")}
        cfg.user_hashes |= hash_entries(key, {u for u in users if u and u.lower() not in GENERIC_USERS}, lower=True)
        if os.environ.get("NTFY_TOPIC"):
            topics.append(os.environ["NTFY_TOPIC"])
    for f in cfg.topic_env_files:
        topics += read_env_topics(f)
    cfg.topic_hashes = hash_entries(key, topics, lower=False)
    return cfg


def machine_key(path: str) -> bytes:
    try:
        mid = Path(path).read_bytes().strip()
    except OSError as e:
        raise UsageError(f"cannot read machine id {path}: {e.strerror}") from e
    if not mid:
        raise UsageError(f"machine id {path} is empty")
    return hashlib.sha256(b"pft-pubscan\0" + mid).digest()


# -- sources -----------------------------------------------------------------------------------------------
def git(repo: str, *args, text: bool = False) -> bytes | str:
    r = subprocess.run(["git", "-C", repo, *args], check=False, capture_output=True, stdin=subprocess.DEVNULL)
    if r.returncode != 0:
        raise UsageError(f"git {' '.join(args[:2])} failed: {r.stderr.decode(errors='replace').strip()}")
    return r.stdout.decode("utf-8", "surrogateescape") if text else r.stdout


def decode_lines(data: bytes):
    if b"\0" in data[:8192]:
        return None
    return list(enumerate(data.decode("utf-8", "surrogateescape").splitlines(), start=1))


class Stats:
    def __init__(self):
        self.files = 0
        self.skipped = Counter()
        self.commits = 0


def scan_files(sc: Scanner, targets, stats: Stats):
    findings = []
    for t in targets:
        base = Path(t)
        if not base.exists():
            raise UsageError(f"no such file or directory: {t}")
        items = [base] if base.is_file() else sorted(base.rglob("*"))
        for p in items:
            if SKIP_DIRS & set(p.relative_to(base).parts) or p.is_symlink() or not p.is_file():
                continue
            rel = str(p.relative_to(base)) if base.is_dir() else str(p)
            if sc.skipped(rel):
                stats.skipped["config"] += 1
                continue
            if p.stat().st_size > sc.cfg.max_bytes:
                stats.skipped["size"] += 1
                continue
            lines = decode_lines(p.read_bytes())
            if lines is None:
                stats.skipped["binary"] += 1
                continue
            stats.files += 1
            findings += sc.scan_lines(rel if base.is_file() else str(Path(t) / rel), lines)
    return findings


def blob_batch(repo: str, shas):
    r = subprocess.run(
        ["git", "-C", repo, "cat-file", "--batch"],
        check=False,
        input="".join(s + "\n" for s in shas).encode(),
        capture_output=True,
    )
    if r.returncode != 0:
        raise UsageError("git cat-file --batch failed")
    data, pos, out = r.stdout, 0, []
    for _ in shas:
        nl = data.index(b"\n", pos)
        size = int(data[pos:nl].split()[2])
        out.append(data[nl + 1 : nl + 1 + size])
        pos = nl + 1 + size + 1
    return out


def scan_tree(sc: Scanner, repo: str, rev: str, stats: Stats):
    entries = []
    for rec in git(repo, "ls-tree", "-r", "-z", "--full-tree", "-l", rev).split(b"\0"):
        if not rec:
            continue
        meta, path = rec.split(b"\t", 1)
        mode, typ, sha, size = meta.split()
        path = path.decode("utf-8", "surrogateescape")
        if typ != b"blob" or mode == b"120000" or mode == b"160000":
            continue
        if sc.skipped(path):
            stats.skipped["config"] += 1
        elif int(size) > sc.cfg.max_bytes:
            stats.skipped["size"] += 1
        else:
            entries.append((path, sha.decode()))
    findings = []
    for (path, _sha), data in zip(entries, blob_batch(repo, [s for _, s in entries])):
        lines = decode_lines(data)
        if lines is None:
            stats.skipped["binary"] += 1
            continue
        stats.files += 1
        findings += sc.scan_lines(path, lines)
    return findings


HUNK_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")


def added_lines(diff: str):
    """Map path -> set of added line numbers from a `git diff -U0` text."""
    out, path = {}, None
    for line in diff.splitlines():
        if line.startswith("+++ "):
            path = line[6:] if line.startswith("+++ b/") else None
            continue
        m = HUNK_RE.match(line)
        if m and path is not None:
            start, count = int(m.group(1)), int(m.group(2) if m.group(2) is not None else 1)
            out.setdefault(path, set()).update(range(start, start + count))
    return out


def scan_staged(sc: Scanner, repo: str, stats: Stats):
    names = [n for n in git(repo, "diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR").split(b"\0") if n]
    if not names:
        return []
    diff = git(
        repo,
        "-c",
        "core.quotepath=off",
        "diff",
        "--cached",
        "-U0",
        "--no-color",
        "--no-ext-diff",
        "--no-renames",
        "--diff-filter=ACMR",
        text=True,
    )
    added = added_lines(diff)
    findings = []
    for raw in names:
        path = raw.decode("utf-8", "surrogateescape")
        if sc.skipped(path):
            stats.skipped["config"] += 1
            continue
        data = git(repo, "show", f":{path}")
        if len(data) > sc.cfg.max_bytes:
            stats.skipped["size"] += 1
            continue
        lines = decode_lines(data)
        if lines is None:
            stats.skipped["binary"] += 1
            continue
        stats.files += 1
        want = added.get(path, set())
        findings += [f for f in sc.scan_lines(path, lines) if f.line in want]
    return findings


def scan_history(sc: Scanner, repo: str, rev_args, stats: Stats):
    out = subprocess.Popen(
        [
            "git",
            "-C",
            repo,
            "-c",
            "core.quotepath=off",
            "log",
            *rev_args,
            "-p",
            "-U0",
            "--no-color",
            "--no-ext-diff",
            "--no-renames",
            "--format=commit %H",
        ],
        stdout=subprocess.PIPE,
        stdin=subprocess.DEVNULL,
    )
    findings, commit, path, lines, lineno = [], "", None, [], 0

    def flush():
        nonlocal lines
        if path is not None and lines and not sc.skipped(path):
            findings.extend(sc.scan_lines(path, lines, commit))
        lines = []

    for raw in out.stdout:
        line = raw.decode("utf-8", "surrogateescape").rstrip("\n")
        if line.startswith("commit ") and len(line) == 47:
            flush()
            commit, path = line[7:], None
            stats.commits += 1
        elif line.startswith("diff --git "):
            flush()
            path = None
        elif line.startswith("+++ "):
            path = line[6:] if line.startswith("+++ b/") else None
            if path is not None:
                stats.files += 1
        elif line.startswith("@@"):
            m = HUNK_RE.match(line)
            lineno = int(m.group(1)) if m else 0
        elif line.startswith("+") and path is not None:
            lines.append((lineno, line[1:]))
            lineno += 1
    flush()
    if out.wait() != 0:
        raise UsageError("git log failed (bad revision range?)")
    return findings


# -- output ------------------------------------------------------------------------------------------------
def report(findings, stats: Stats, mode: str, args) -> None:
    counts = Counter(f.rule for f in findings)
    private = mode == "history"
    if args.json:
        doc = {
            "version": VERSION,
            "mode": mode,
            "files_scanned": stats.files,
            "skipped": dict(stats.skipped),
            "counts": {r: counts.get(r, 0) for r in RULES},
            "total": len(findings),
        }
        if private:
            doc["commits_scanned"] = stats.commits
            doc["commits_with_findings"] = len({f.commit for f in findings})
        if not args.summary and (not private or args.details):
            doc["findings"] = [
                {
                    "rule": f.rule,
                    "path": f.path,
                    "line": f.line,
                    "fp": f.fp,
                    **({"commit": f.commit} if private else {}),
                }
                for f in findings
            ]
        print(json.dumps(doc, indent=1, sort_keys=True))
        return
    if private:
        print("PRIVATE: history findings show where values were ever committed. Do not publish them.")
    if not args.summary and (not private or args.details):
        for f in findings:
            where = f"{f.commit[:12]}:{f.path}" if private else f.path
            print(f"{where}:{f.line}: {f.rule} fp={f.fp}")
    if args.summary or private or not args.quiet:
        for r in RULES:
            print(f"count {r:<18} {counts.get(r, 0)}")
    skipped = " ".join(f"{k}={v}" for k, v in sorted(stats.skipped.items())) or "none"
    extra = f" commits={stats.commits} commits_with_findings={len({f.commit for f in findings})}" if private else ""
    print(
        f"RESULT: {'FINDINGS' if findings else 'CLEAN'} - {len(findings)} finding(s) in {stats.files} file(s)"
        f"{extra} skipped: {skipped} -> exit {1 if findings else 0}"
    )


def default_configs(repo: str | None):
    out = []
    if repo:
        try:
            top = git(repo, "rev-parse", "--show-toplevel", text=True).strip()
        except UsageError:
            top = repo
        if Path(top, ".pubscan.conf").is_file():
            out.append(str(Path(top, ".pubscan.conf")))
    if Path("/etc/pft-pubscan.conf").is_file():
        out.append("/etc/pft-pubscan.conf")
    return out


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="pft-pubscan", description=__doc__.splitlines()[0])
    ap.add_argument(
        "--config",
        action="append",
        default=None,
        help="config file (repeatable; default: <repo>/.pubscan.conf and /etc/pft-pubscan.conf)",
    )
    ap.add_argument(
        "--machine-id",
        default=os.environ.get("PUBSCAN_MACHINE_ID", "/etc/machine-id"),
        help="file whose contents key the fingerprints (default /etc/machine-id)",
    )
    ap.add_argument("--no-auto", action="store_true", help="do not add this host's name, user and NTFY_TOPIC")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--summary", action="store_true", help="per-rule counts only")
    ap.add_argument("--quiet", "-q", action="store_true", help="findings and RESULT line only")
    sub = ap.add_subparsers(dest="mode", required=True)
    p = sub.add_parser("files", help="scan files and directories")
    p.add_argument("paths", nargs="+")
    p = sub.add_parser("tree", help="scan every file of a git revision (default HEAD)")
    p.add_argument("--repo", default=".")
    p.add_argument("--rev", default="HEAD")
    p = sub.add_parser("staged", help="scan added lines of the staged diff (pre-commit hook)")
    p.add_argument("--repo", default=".")
    p = sub.add_parser("history", help="opt-in: scan added lines of every commit (PRIVATE output)")
    p.add_argument("--repo", default=".")
    p.add_argument("--details", action="store_true", help="list each finding (commit:path:line), not just counts")
    p.add_argument("revs", nargs="*", help="git log revision arguments (default --all)")
    p = sub.add_parser("hash", help="print the hmac: form of a value for config files (reads stdin if no value)")
    p.add_argument("value", nargs="?")
    p.add_argument("--lower", action="store_true", help="lower-case first (use for hostnames/usernames)")
    sub.add_parser("rules", help="list rule ids")
    sub.add_parser("version")
    args = ap.parse_args(argv)
    try:
        if args.mode == "version":
            print(f"pft-pubscan {VERSION}")
            return 0
        if args.mode == "rules":
            for r, d in RULES.items():
                print(f"{r:<18} {d}")
            return 0
        key = machine_key(args.machine_id)
        if args.mode == "hash":
            v = args.value if args.value is not None else sys.stdin.readline().rstrip("\n")
            if not v:
                raise UsageError("empty value")
            v = v.lower() if args.lower else v
            print("hmac:" + hmac.new(key, v.encode(), hashlib.sha256).hexdigest())
            return 0
        repo = getattr(args, "repo", None)
        cfgs = args.config if args.config is not None else default_configs(repo)
        sc = Scanner(load_config(cfgs, key, False if args.no_auto else None), key)
        stats = Stats()
        if args.mode == "files":
            findings = scan_files(sc, args.paths, stats)
        elif args.mode == "tree":
            findings = scan_tree(sc, repo, args.rev, stats)
        elif args.mode == "staged":
            findings = scan_staged(sc, repo, stats)
        else:
            findings = scan_history(sc, repo, args.revs or ["--all"], stats)
        report(findings, stats, args.mode, args)
        return 1 if findings else 0
    except UsageError as e:
        print(f"pft-pubscan: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
