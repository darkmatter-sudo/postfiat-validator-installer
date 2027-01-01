#!/usr/bin/env python3
"""Prometheus exporter for a local Post Fiat node (polls server_info on admin RPC)."""
import json
import os
import re
import stat
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

RPC_URL = os.environ.get("PFT_RPC_URL", "http://127.0.0.1:5005")
LISTEN_ADDR = os.environ.get("PFT_EXPORTER_ADDR", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("PFT_EXPORTER_PORT", "9877"))
DISK_PATH = os.environ.get("PFT_DISK_PATH", "/")
MAINT_FLAG = os.environ.get("PFT_MAINT_FLAG", "/var/lib/pft-maint/flag.json")
MAINT_MAX_TTL = int(os.environ.get("PFT_MAINT_MAX_TTL", "14400"))
TEXTFILE_DIR = os.environ.get("PFT_TEXTFILE_DIR", "/var/lib/pft-exporter/textfile")
SAMPLE_RE = re.compile(r"^[a-zA-Z_:][a-zA-Z0-9_:]*(\{[^{}]*\})? [-+0-9.eE]+$|^[a-zA-Z_:][a-zA-Z0-9_:]* [-+]?(Inf|NaN)$")
QUORUM_UNSET = 4294967295  # validation_quorum is UINT32 max while the UNL is not loaded yet
STATES = ["disconnected", "connected", "syncing", "tracking", "full", "validating", "proposing"]


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")


def fetch_info():
    body = json.dumps({"method": "server_info", "params": [{}]}).encode()
    req = urllib.request.Request(RPC_URL, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=5) as r:
        return json.load(r)["result"]["info"]


def disk_lines():
    try:
        st = os.statvfs(DISK_PATH)
    except OSError:
        return []
    return ["# HELP pft_disk_size_bytes Size of the filesystem holding PFT_DISK_PATH",
            "# TYPE pft_disk_size_bytes gauge", "pft_disk_size_bytes %d" % (st.f_blocks * st.f_frsize),
            "# HELP pft_disk_avail_bytes Bytes available to unprivileged users on that filesystem",
            "# TYPE pft_disk_avail_bytes gauge", "pft_disk_avail_bytes %d" % (st.f_bavail * st.f_frsize)]


def maint_state(path=MAINT_FLAG, now=None, check_owner=True):
    """Return (active, malformed) for a pft-maint flag, using the same checks as `pft-maint active`."""
    now = time.time() if now is None else now
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return 0, 0
    except OSError:
        return 0, 1
    if not stat.S_ISREG(st.st_mode) or (check_owner and st.st_uid != 0) or st.st_mode & 0o022 or st.st_size > 4096:
        return 0, 1
    try:
        with open(path) as f:
            j = json.load(f)
        ok = (j.get("v") == 1 and all(isinstance(j.get(k), str) for k in ("id", "reason", "host"))
              and all(isinstance(j.get(k), (int, float)) and not isinstance(j.get(k), bool) for k in ("start", "expiry"))
              and j["start"] < j["expiry"] and j["expiry"] - j["start"] <= MAINT_MAX_TTL and j["start"] <= now + 60)
    except (OSError, ValueError, AttributeError):
        ok = False
    if not ok:
        return 0, 1
    return (1 if now < j["expiry"] else 0), 0


def maint_lines():
    active, malformed = maint_state()
    return ["# HELP pft_maint_active 1 while a valid pft-maint window is open (excluded from the SLO budget)",
            "# TYPE pft_maint_active gauge", "pft_maint_active %d" % active,
            "# HELP pft_maint_flag_malformed 1 if a pft-maint flag exists but fails validation (not a window)",
            "# TYPE pft_maint_flag_malformed gauge", "pft_maint_flag_malformed %d" % malformed]


def textfile_lines(d=None):
    """Append *.prom files from TEXTFILE_DIR (written atomically by add-ons such as ../divergence).
    A file is skipped whole (and counted in pft_textfile_errors) if it is not a regular file, is over 64 KiB, or
    has any line that is not a comment or a plain `name{labels} value` sample. Dotfiles are temp files: ignored."""
    d = TEXTFILE_DIR if d is None else d
    out, mtimes, errors = [], [], 0
    try:
        names = sorted(n for n in os.listdir(d) if n.endswith(".prom") and not n.startswith("."))
    except FileNotFoundError:
        names = []
    except OSError:
        names, errors = [], 1
    for n in names:
        p = os.path.join(d, n)
        try:
            st = os.lstat(p)
            if not stat.S_ISREG(st.st_mode) or st.st_size > 65536:
                raise ValueError(n)
            with open(p) as f:
                lines = [ln for ln in f.read().splitlines() if ln.strip()]
            if not all(ln.startswith("#") or SAMPLE_RE.match(ln) for ln in lines):
                raise ValueError(n)
        except (OSError, ValueError, UnicodeDecodeError):
            errors += 1
            continue
        out += lines
        mtimes.append('pft_textfile_mtime_seconds{file="%s"} %d' % (esc(n), int(st.st_mtime)))
    return out + ["# HELP pft_textfile_mtime_seconds mtime of each textfile read from PFT_TEXTFILE_DIR",
                  "# TYPE pft_textfile_mtime_seconds gauge"] + mtimes + [
        "# HELP pft_textfile_errors Textfiles skipped (unreadable, too big or malformed)",
        "# TYPE pft_textfile_errors gauge", "pft_textfile_errors %d" % errors]


def int_field(v, hi=None):
    """v as int when it is a non-negative integer (<= hi), else None; bool, null, strings and floats are rejected."""
    if isinstance(v, bool) or not isinstance(v, int) or v < 0 or (hi is not None and v > hi):
        return None
    return v


def consensus_lines(info):
    """pft_last_close_proposers / pft_validation_quorum; each is omitted when absent or invalid (never defaulted)."""
    lc = info.get("last_close") if isinstance(info.get("last_close"), dict) else {}
    out = []
    proposers = int_field(lc.get("proposers"))
    if proposers is not None:
        out += ["# HELP pft_last_close_proposers Trusted validators that proposed in the last consensus round",
                "# TYPE pft_last_close_proposers gauge", "pft_last_close_proposers %d" % proposers]
    quorum = int_field(info.get("validation_quorum"), hi=QUORUM_UNSET - 1)
    if quorum is not None:
        out += ["# HELP pft_validation_quorum Validations needed to fully validate a ledger (server_info)",
                "# TYPE pft_validation_quorum gauge", "pft_validation_quorum %d" % quorum]
    return out


def render():
    out = disk_lines() + maint_lines() + textfile_lines()
    try:
        info = fetch_info()
    except Exception:
        out += ["# HELP pft_up 1 if server_info was fetched", "# TYPE pft_up gauge", "pft_up 0"]
        return "\n".join(out) + "\n"
    state = info.get("server_state", "unknown")
    out += ["# HELP pft_up 1 if server_info was fetched", "# TYPE pft_up gauge", "pft_up 1",
            "# HELP pft_server_state Numeric server_state (index in disconnected..proposing, -1 unknown)",
            "# TYPE pft_server_state gauge",
            'pft_server_state{state="%s"} %d' % (esc(state), STATES.index(state) if state in STATES else -1),
            "# HELP pft_peers Connected peers", "# TYPE pft_peers gauge",
            "pft_peers %d" % int(info.get("peers", 0))]
    ranges = re.findall(r"(\d+)(?:-(\d+))?", info.get("complete_ledgers", ""))
    out += ["# HELP pft_complete_ledgers_ranges Number of comma-separated ranges in complete_ledgers "
            "(1 = contiguous, >1 = gaps, 0 = empty)",
            "# TYPE pft_complete_ledgers_ranges gauge", "pft_complete_ledgers_ranges %d" % len(ranges)]
    if ranges:
        lo = int(ranges[0][0])
        hi = int(ranges[-1][1] or ranges[-1][0])
        held = sum(int(b or a) - int(a) + 1 for a, b in ranges)
        out += ["# TYPE pft_complete_ledgers_lowest gauge", "pft_complete_ledgers_lowest %d" % lo,
                "# TYPE pft_complete_ledgers_highest gauge", "pft_complete_ledgers_highest %d" % hi,
                "# TYPE pft_complete_ledgers_span gauge", "pft_complete_ledgers_span %d" % (hi - lo + 1),
                "# HELP pft_complete_ledgers_missing Ledgers missing between lowest and highest",
                "# TYPE pft_complete_ledgers_missing gauge",
                "pft_complete_ledgers_missing %d" % (hi - lo + 1 - held)]
    lc = info.get("last_close") or {}
    out += ["# HELP pft_load_factor server_info load_factor (1 = unloaded)", "# TYPE pft_load_factor gauge",
            "pft_load_factor %s" % float(info.get("load_factor", 1)),
            "# HELP pft_close_time_offset_seconds server_info close_time_offset (0 when absent)",
            "# TYPE pft_close_time_offset_seconds gauge",
            "pft_close_time_offset_seconds %s" % float(info.get("close_time_offset", 0)),
            "# HELP pft_last_close_converge_seconds Consensus converge time of the last close",
            "# TYPE pft_last_close_converge_seconds gauge",
            "pft_last_close_converge_seconds %s" % float(lc.get("converge_time_s", 0)),
            "# HELP pft_uptime_seconds postfiatd process uptime (resets on restart)",
            "# TYPE pft_uptime_seconds gauge", "pft_uptime_seconds %d" % int(info.get("uptime", 0)),
            "# HELP pft_validator_configured 1 if a validator key is loaded (pubkey_validator set)",
            "# TYPE pft_validator_configured gauge",
            "pft_validator_configured %d" % (info.get("pubkey_validator", "none") not in ("", "none"))]
    out += consensus_lines(info)
    vl = info.get("validated_ledger")
    if vl:
        out += ["# HELP pft_validated_ledger_age_seconds Age of newest validated ledger",
                "# TYPE pft_validated_ledger_age_seconds gauge",
                "pft_validated_ledger_age_seconds %s" % vl.get("age", 0),
                "# TYPE pft_validated_ledger_seq gauge", "pft_validated_ledger_seq %s" % vl.get("seq", 0)]
    out += ["# HELP pft_build_info Build version (info metric)", "# TYPE pft_build_info gauge",
            'pft_build_info{version="%s"} 1' % esc(info.get("build_version", "unknown"))]
    return "\n".join(out) + "\n"


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_response(404)
            self.end_headers()
            return
        data = render().encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    HTTPServer((LISTEN_ADDR, LISTEN_PORT), H).serve_forever()
