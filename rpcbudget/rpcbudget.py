#!/usr/bin/env python3
"""rpcbudget: count the RPC requests that reach postfiatd from a passive capture.

Stdlib only. Reads a classic pcap (Linux cooked v1/v2 or Ethernet), reassembles every
TCP flow to the RPC ports, and parses the requests and responses inside them:

  5005        HTTP JSON-RPC (POST bodies, Content-Length)
  6005, 6006  WebSocket (HTTP upgrade, then RFC 6455 frames; client frames unmasked)
  50051       gRPC (counted as connections and bytes only)

For each request it records the time, source address, port, method, the response
time, whether the response carried "warning": "load", and slowDown/other errors.
Then it prices each request with postfiatd's resource-manager charges and models the
per-source balance the node keeps (decaying sample, 32 s window), so measured
traffic can be compared with the warn (5000) and drop (25000) thresholds.

usage:
  rpcbudget.py summarize PCAP [--label L]            -> JSON summary on stdout
  rpcbudget.py requests PCAP                         -> one JSON line per request
  rpcbudget.py summarize REQUESTS.jsonl [--samples BALANCE.log]  (same, from a request log)
  rpcbudget.py whatif PCAP|JSONL --samples LOG [--keep-every N] [--remote-zero]
  rpcbudget.py ladder DIR                            -> ladder table (markdown)
  rpcbudget.py budget SUMMARY.json [SUMMARY.json...] -> budget table (markdown)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import struct
import sys
from collections import Counter, defaultdict
from dataclasses import dataclass, field

RPC_PORTS = {5005: "http", 6005: "ws", 6006: "ws", 50051: "grpc"}

# postfiatd v1.0.9 (tag 32723c15) resource charges, src/libxrpl/resource/Fees.cpp:33-37
FEE_REFERENCE = 20  # default for every RPC, ServerHandler.cpp:885
FEE_EXCEPTION = 100  # handler threw / reference load raised, RPCHandler.cpp:211-212
FEE_MALFORMED = 100  # unparsable request, ServerHandler.cpp:484
FEE_MEDIUM = 400
FEE_HEAVY = 3000
FEE_WARNING = 4000  # Fees.cpp:43, charged by Logic::warn() each time it returns true
MEDIUM_METHODS = {
    "account_channels", "account_lines", "account_objects", "account_offers", "account_tx",
    "book_offers", "nft_buy_offers", "nft_sell_offers", "simulate", "submit", "subscribe",
    "tx_history",
}
HEAVY_METHODS = {
    "gateway_balances", "ripple_path_find", "sign", "sign_for", "submit_multisigned",
}
# Tuning.h:31,35,40
WARN_THRESHOLD = 5000
DROP_THRESHOLD = 25000
DECAY_WINDOW = 32


def charge(method: str | None, params: dict | None = None) -> int:
    """Charge postfiatd applies to one non-admin request (see module constants)."""
    if not method:
        return FEE_MALFORMED
    if method in HEAVY_METHODS:
        return FEE_HEAVY
    if method in MEDIUM_METHODS:
        return FEE_MEDIUM
    if method == "path_find" and (params or {}).get("subcommand") == "create":
        return FEE_HEAVY
    if method == "ledger" and params and (params.get("full") or params.get("accounts")):
        return FEE_MEDIUM if params.get("binary") else FEE_HEAVY
    return FEE_REFERENCE


# ---------------------------------------------------------------- pcap reading

@dataclass
class Packet:
    ts: float
    src: str
    sport: int
    dst: str
    dport: int
    seq: int
    flags: int
    payload: bytes


def _ipv4(b: bytes) -> str:
    return ".".join(str(x) for x in b)


def read_pcap(path: str) -> tuple[list[Packet], dict]:
    """Return the TCP/IPv4 packets of a classic pcap and counters about the rest."""
    stats = Counter()
    pkts: list[Packet] = []
    with open(path, "rb") as fh:
        data = fh.read()
    if len(data) < 24:
        raise ValueError(f"{path}: not a pcap (too short)")
    magic = data[:4]
    if magic in (b"\xd4\xc3\xb2\xa1", b"\x4d\x3c\xb2\xa1"):
        end = "<"
    elif magic in (b"\xa1\xb2\xc3\xd4", b"\xa1\xb2\x3c\x4d"):
        end = ">"
    else:
        raise ValueError(f"{path}: not a classic pcap (magic {magic.hex()})")
    nano = magic in (b"\x4d\x3c\xb2\xa1", b"\xa1\xb2\x3c\x4d")
    linktype = struct.unpack(end + "I", data[20:24])[0]
    off = 24
    while off + 16 <= len(data):
        sec, frac, incl, _orig = struct.unpack(end + "IIII", data[off:off + 16])
        off += 16
        frame = data[off:off + incl]
        off += incl
        if len(frame) < incl:
            stats["truncated_file"] += 1
            break
        ts = sec + frac / (1e9 if nano else 1e6)
        if linktype == 276:  # LINUX_SLL2
            proto, ip = struct.unpack(">H", frame[0:2])[0], frame[20:]
        elif linktype == 113:  # LINUX_SLL
            proto, ip = struct.unpack(">H", frame[14:16])[0], frame[16:]
        elif linktype == 1:  # Ethernet
            proto, ip = struct.unpack(">H", frame[12:14])[0], frame[14:]
        else:
            raise ValueError(f"{path}: unsupported link type {linktype}")
        if proto != 0x0800 or len(ip) < 20:
            stats["non_ipv4"] += 1
            continue
        ihl = (ip[0] & 0x0F) * 4
        total = struct.unpack(">H", ip[2:4])[0]
        if ip[9] != 6:
            stats["non_tcp"] += 1
            continue
        tcp = ip[ihl:total] if total >= ihl else ip[ihl:]
        if len(tcp) < 20:
            stats["short_tcp"] += 1
            continue
        sport, dport, seq = struct.unpack(">HHI", tcp[0:8])
        doff = (tcp[12] >> 4) * 4
        pkts.append(Packet(ts, _ipv4(ip[12:16]), sport, _ipv4(ip[16:20]), dport, seq,
                           tcp[13], bytes(tcp[doff:])))
    stats["tcp_packets"] = len(pkts)
    stats["linktype"] = linktype
    return pkts, dict(stats)


# ---------------------------------------------------------------- flow reassembly

@dataclass
class Flow:
    client: str
    cport: int
    server: str
    port: int
    first_ts: float
    # direction -> list of (ts, seq, payload)
    segs: dict = field(default_factory=lambda: {"c2s": [], "s2c": []})
    syn: bool = False


def flows_of(pkts: list[Packet]) -> list[Flow]:
    flows: dict[tuple, Flow] = {}
    for p in pkts:
        if p.dport in RPC_PORTS:
            key, d = (p.src, p.sport, p.dst, p.dport), "c2s"
        elif p.sport in RPC_PORTS:
            key, d = (p.dst, p.dport, p.src, p.sport), "s2c"
        else:
            continue
        f = flows.get(key)
        # a new SYN on a reused 4-tuple starts a new flow
        if d == "c2s" and p.flags & 0x02 and not p.flags & 0x10 and f is not None and f.segs["c2s"]:
            flows[(key, p.ts)] = f
            f = None
        if f is None:
            f = flows[key] = Flow(*key, first_ts=p.ts)
        if d == "c2s" and p.flags & 0x02:
            f.syn = True
        if p.payload:
            f.segs[d].append((p.ts, p.seq, p.payload))
    return sorted(flows.values(), key=lambda f: f.first_ts)


def stream(segs: list) -> list[tuple[int, float, bytes]]:
    """Order segments by sequence (mod 2^32 relative to the first) and drop
    retransmitted/overlapping bytes. Returns [(offset, ts, bytes)]."""
    if not segs:
        return []
    base = segs[0][1]
    out, seen_end = [], 0
    for ts, seq, pl in sorted(segs, key=lambda s: ((s[1] - base) % 2**32, s[0])):
        rel = (seq - base) % 2**32
        if rel + len(pl) <= seen_end:
            continue
        if rel < seen_end:
            pl, rel = pl[seen_end - rel:], seen_end
        out.append((rel, ts, pl))
        seen_end = rel + len(pl)
    return out


class Buf:
    """A reassembled byte stream that can map an offset back to its packet time."""

    def __init__(self, segs: list):
        self.parts = stream(segs)
        self.data = b"".join(p[2] for p in self.parts)
        # offsets are contiguous after stream(); gaps (lost packets) are concatenated
        self.starts, pos = [], 0
        for _rel, ts, pl in self.parts:
            self.starts.append((pos, ts))
            pos += len(pl)

    def ts_at(self, pos: int) -> float | None:
        ts = None
        for start, t in self.starts:
            if start > pos:
                break
            ts = t
        return ts


# ---------------------------------------------------------------- protocol parsing

def _headers(raw: bytes) -> tuple[str, dict]:
    lines = raw.decode("latin-1").split("\r\n")
    hdr = {}
    for ln in lines[1:]:
        if ":" in ln:
            k, v = ln.split(":", 1)
            hdr[k.strip().lower()] = v.strip()
    return lines[0], hdr


def http_messages(buf: Buf, start_tokens: tuple[bytes, ...]) -> list[dict]:
    """Split an HTTP/1.1 byte stream into messages with Content-Length bodies."""
    msgs, data, pos = [], buf.data, 0
    while pos < len(data):
        nxt = min((i for i in (data.find(t, pos) for t in start_tokens) if i >= 0), default=-1)
        if nxt < 0:
            break
        if nxt > pos:
            msgs.append({"resync_skipped": nxt - pos})
        he = data.find(b"\r\n\r\n", nxt)
        if he < 0:
            msgs.append({"incomplete": True, "ts": buf.ts_at(nxt)})
            break
        first, hdr = _headers(data[nxt:he])
        clen = int(hdr.get("content-length", "0") or 0)
        body = data[he + 4: he + 4 + clen]
        m = {"first": first, "hdr": hdr, "body": body, "ts": buf.ts_at(nxt),
             "end_ts": buf.ts_at(max(nxt, he + 4 + clen - 1)), "complete": len(body) == clen}
        msgs.append(m)
        pos = he + 4 + clen
        if first.startswith("HTTP/1.1 101") or hdr.get("upgrade", "").lower() == "websocket":
            m["upgrade_at"] = pos
            break
    return msgs


def ws_frames(buf: Buf, pos: int) -> list[dict]:
    """Parse RFC 6455 frames from offset pos; unmask client frames; join fragments."""
    data, out, partial, ts0 = buf.data, [], b"", None
    while pos + 2 <= len(data):
        b0, b1 = data[pos], data[pos + 1]
        fin, op, masked, ln = b0 & 0x80, b0 & 0x0F, b1 & 0x80, b1 & 0x7F
        hp = pos + 2
        if ln == 126:
            if hp + 2 > len(data):
                break
            ln = struct.unpack(">H", data[hp:hp + 2])[0]
            hp += 2
        elif ln == 127:
            if hp + 8 > len(data):
                break
            ln = struct.unpack(">Q", data[hp:hp + 8])[0]
            hp += 8
        key = b""
        if masked:
            key = data[hp:hp + 4]
            hp += 4
        if hp + ln > len(data):
            out.append({"incomplete": True, "ts": buf.ts_at(pos)})
            break
        pl = data[hp:hp + ln]
        if masked:
            pl = bytes(c ^ key[i % 4] for i, c in enumerate(pl))
        if op in (1, 2, 0):
            if op != 0:
                ts0 = buf.ts_at(pos)
            partial += pl
            if fin:
                out.append({"op": "text", "body": partial, "ts": ts0, "end_ts": buf.ts_at(hp + ln - 1)})
                partial = b""
        elif op == 8:
            out.append({"op": "close", "ts": buf.ts_at(pos)})
        pos = hp + ln
    return out


def tls_app_records(data: bytes) -> int:
    """Number of TLS application-data records (type 23) in a reassembled stream."""
    pos, n = 0, 0
    while pos + 5 <= len(data) and data[pos + 1] == 3:
        n += data[pos] == 23
        pos += 5 + struct.unpack(">H", data[pos + 3:pos + 5])[0]
    return n


def _json(body: bytes):
    try:
        return json.loads(body)
    except (ValueError, UnicodeDecodeError):
        return None


def _req_method(j) -> tuple[str | None, dict | None, object]:
    if not isinstance(j, dict):
        return None, None, None
    method = j.get("method") or j.get("command")
    params = j.get("params")
    if isinstance(params, list) and params and isinstance(params[0], dict):
        params = params[0]
    elif not isinstance(params, dict):
        params = {k: v for k, v in j.items() if k not in ("method", "command", "id")}
    return (method if isinstance(method, str) else None), params, j.get("id")


def _resp_flags(j) -> dict:
    """warning/slowDown/error flags of one response, wherever postfiatd put them."""
    if not isinstance(j, dict):
        return {"warning": None, "error": None, "parsed": False}
    res = j.get("result") if isinstance(j.get("result"), dict) else {}
    warning = j.get("warning") or res.get("warning")
    error = res.get("error") or j.get("error")
    return {"warning": warning if isinstance(warning, str) else None,
            "error": error if isinstance(error, str) else None, "parsed": True}


def requests_of(flows: list[Flow]) -> tuple[list[dict], Counter]:
    """One record per request: ts, src, port, method, charge, latency, warning, error."""
    reqs, stats = [], Counter()
    for f in flows:
        kind = RPC_PORTS[f.port]
        c2s, s2c = Buf(f.segs["c2s"]), Buf(f.segs["s2c"])
        base = {"src": f.client, "port": f.port, "transport": kind}
        if kind == "grpc":
            stats["grpc_flows"] += 1
            stats["grpc_bytes_c2s"] += len(c2s.data)
            continue
        if kind == "ws" and c2s.data[:1] in (b"\x16", b"\x17") and c2s.data[1:2] == b"\x03":
            # port_ws_public is wss: count TLS application-data records (one per client
            # message in practice); methods cannot be seen without the keys
            stats["wss_flows"] += 1
            recs = tls_app_records(c2s.data)
            stats["wss_records_c2s"] += recs
            stats[f"wss_records_c2s_from_{f.client}"] += recs
            stats["wss_bytes_s2c"] += len(s2c.data)
            continue
        q = http_messages(c2s, (b"POST ", b"GET "))
        r = http_messages(s2c, (b"HTTP/1.",))
        stats["flows_" + kind] += 1
        if not f.syn:
            stats["flows_started_before_capture"] += 1
        stats["resync_skips"] += sum(1 for m in q + r if "resync_skipped" in m)
        q = [m for m in q if "first" in m]
        r = [m for m in r if "first" in m]
        if kind == "http" or not (q and "upgrade_at" in q[-1]):
            for i, m in enumerate(q):
                if not m["first"].startswith("POST"):
                    stats["http_non_post"] += 1
                    continue
                method, params, _ = _req_method(_json(m["body"]))
                resp = r[i] if i < len(r) else None
                rec = dict(base, ts=m["ts"], method=method, charge=charge(method, params))
                if resp is None:
                    stats["http_no_response"] += 1
                    rec.update(latency_ms=None, warning=None, error="no_response", status=None)
                else:
                    fl = _resp_flags(_json(resp["body"]))
                    st = resp["first"].split(" ")[1] if " " in resp["first"] else "?"
                    lat = (resp["end_ts"] - m["ts"]) * 1000 if resp["end_ts"] and m["ts"] else None
                    rec.update(latency_ms=round(lat, 3) if lat is not None else None,
                               warning=fl["warning"], error=fl["error"], status=st)
                reqs.append(rec)
            continue
        # websocket: client frames are requests; server frames are responses or stream messages
        cf = [x for x in ws_frames(c2s, q[-1]["upgrade_at"]) if x.get("op") == "text"]
        up = next((m for m in r if "upgrade_at" in m), None)
        sf = [x for x in ws_frames(s2c, up["upgrade_at"])] if up else []
        by_id: dict = {}
        pending = []
        for x in sf:
            if x.get("op") != "text":
                continue
            j = _json(x["body"])
            if isinstance(j, dict) and j.get("type") == "response":
                if "id" in j:
                    by_id.setdefault(json.dumps(j["id"]), []).append((x, j))
                else:
                    pending.append((x, j))
            else:
                stats["ws_stream_messages"] += 1
        for x in cf:
            method, params, rid = _req_method(_json(x["body"]))
            rec = dict(base, ts=x["ts"], method=method, charge=charge(method, params))
            hit = None
            if rid is not None and by_id.get(json.dumps(rid)):
                hit = by_id[json.dumps(rid)].pop(0)
            elif pending:
                hit = pending.pop(0)
            if hit is None:
                stats["ws_no_response"] += 1
                rec.update(latency_ms=None, warning=None, error="no_response", status=None)
            else:
                fl = _resp_flags(hit[1])
                lat = (hit[0]["end_ts"] - x["ts"]) * 1000 if hit[0]["end_ts"] and x["ts"] else None
                rec.update(latency_ms=round(lat, 3) if lat is not None else None,
                           warning=fl["warning"], error=fl["error"], status="ws")
            reqs.append(rec)
    reqs.sort(key=lambda x: (x["ts"] or 0))
    return reqs, stats


# ---------------------------------------------------------------- balance model

def _us(t: float) -> int:
    return round(t * 1_000_000)


class Sample:
    """DecayingSample<32> exactly as DecayingSample.h decay()/add()/value(): on every
    touch m loses ceil(m/32) per whole elapsed second and m_when moves to now. The
    resource manager's clock is stopwatch() = beast::basic_seconds_clock (chrono.h:118-123),
    which only advances in whole seconds, so callers pass clock(ts), not raw time."""

    def __init__(self, now: float):
        self.m, self.when = 0, _us(now)

    def _decay(self, now: float) -> None:
        now = _us(now)  # integer clock like steady_clock; float differences mis-truncate
        if now == self.when:
            return
        if self.m:
            elapsed = (now - self.when) // 1_000_000
            if elapsed > 4 * DECAY_WINDOW:
                self.m = 0
            else:
                for _ in range(elapsed):
                    self.m -= (self.m + DECAY_WINDOW - 1) // DECAY_WINDOW
        self.when = now

    def add(self, cost: int, now: float) -> int:
        self._decay(now)
        self.m += cost
        return self.m // DECAY_WINDOW

    def value(self, now: float) -> int:
        self._decay(now)
        return self.m // DECAY_WINDOW


TICK_JITTER_US = 100  # wake-up latency spread of the clock thread (model parameter)


def clock(ts: float) -> float:
    """basic_seconds_clock reading at real time ts. Its thread wakes at each whole
    second and stores the full-precision steady_clock::now() (basic_seconds_clock.cpp:
    84-93), i.e. tick k reads k + d_k with a small wake-up latency d_k >= 0. Two ticks
    can therefore be 1 s - (d_k - d_k+1) apart, which duration_cast<seconds> truncates
    to 0: no decay that tick. d_k is modelled as a deterministic pseudo-random value in
    [0, TICK_JITTER_US) so runs are reproducible."""
    k = math.floor(ts)
    d = (int(hashlib.sha256(str(k).encode()).hexdigest()[:8], 16) % TICK_JITTER_US) if TICK_JITTER_US else 0
    return k + d / 1e6


def _remote_at(remote: dict | None, src: str, ts: float) -> int:
    """Last measured remote balance of src at or before ts (0 if unknown)."""
    val = 0
    for t, v in (remote or {}).get(src, []):
        if t > ts:
            break
        val = v
    return val or 0


def model_balance(reqs: list[dict], t0: float, t1: float, reads: dict | None = None,
                  init: dict | None = None, remote: dict | None = None) -> dict:
    """Replay each source's local balance through Sample. Every request is a charge
    followed by the warn() read (ServerHandler.cpp:922-923); `reads` adds other reads of
    the entry ({src: [ts, ...]}, e.g. the blacklist sampler). Returns per source the peak
    and time-weighted mean of the modelled balance, the share of requests that found it at
    or above the warn threshold, and the modelled value at each extra read.
    `init` ({src: (ts, balance)}) starts that source's model from a measured balance at
    ts (m = balance * 32) and ignores its earlier requests.
    The warn() read compares local + remote (gossip import, Entry.h balance()) with the
    threshold and, when at/above it, charges feeWarning (4000) itself (Logic.h warn()):
    `remote` ({src: [(ts, remote_balance), ...]}) supplies the measured remote part."""
    ev: dict[str, list] = defaultdict(list)
    for r in reqs:
        if r["ts"] is not None:
            ev[r["src"]].append((r["ts"], 0, r["charge"]))
    for src, tss in (reads or {}).items():
        ev[src].extend((t, 1, None) for t in tss)
    out = {}
    for src, items in ev.items():
        items.sort(key=lambda x: (x[0], x[1]))
        s = Sample(clock(t0))
        peak, area, last_t, last_b, warned, n, at_reads = 0, 0.0, t0, 0, 0, 0, []
        if init and src in init:
            it, ib = init[src]
            s = Sample(clock(it))
            s.m = ib * DECAY_WINDOW
            items = [x for x in items if x[0] > it]
            peak, last_t, last_b = ib, it, ib
        last_warn, first_warned = None, None
        for ts, kind, cost in items:
            area += last_b * (ts - last_t)
            c = clock(ts)
            if kind == 0:
                s.add(cost, c)
                rem = _remote_at(remote, src, ts)
                # Logic.h warn(): at most one warning (and one feeWarning) per clock tick
                if s.value(c) + rem >= WARN_THRESHOLD and c != last_warn:
                    s.add(FEE_WARNING, c)
                    last_warn = c
                    warned += 1
                    if first_warned is None:
                        first_warned = n + 1
                b = s.value(c)
                n += 1
            else:
                b = s.value(c)
                at_reads.append([iso(ts), b])
            peak, last_t, last_b = max(peak, b), ts, b
        area += last_b * max(0.0, t1 - last_t)
        out[src] = {"modelled_peak": peak,
                    "modelled_mean": round(area / max(t1 - t0, 1e-9), 1),
                    "requests": n, "requests_warned_modelled": warned,
                    "first_warned_request": first_warned}
        if at_reads:
            out[src]["at_reads"] = at_reads
    return out


# ---------------------------------------------------------------- summary

def load_samples(path: str) -> list[tuple[float, dict, dict]]:
    """balance-sampler.sh output -> [(epoch, {address: local}, {address: remote})].
    A log without the remote field (published logs carry the local part only) gives
    remote None; the model then treats remote as 0."""
    import calendar
    import time
    out = []
    with open(path) as fh:
        for ln in fh:
            if not ln.startswith("{"):
                continue
            j = json.loads(ln)
            if j.get("error"):
                continue
            ts = calendar.timegm(time.strptime(j["ts"], "%Y-%m-%dT%H:%M:%SZ"))
            e = j["entries"]
            out.append((float(ts), {k: v["local"] for k, v in e.items()},
                        {k: v.get("remote") for k, v in e.items()}))
    return out


def reconcile(model: dict, samples: list, src: str, tol: float) -> dict:
    """Modelled vs measured local balance of src at every sampler read."""
    meas = {iso(t): b[src] for t, b, _ in samples if src in b}
    pairs = [(meas[t], v) for t, v in model.get(src, {}).get("at_reads", []) if t in meas]
    if not pairs:
        return {"reads": 0}
    err = [abs(m - v) for m, v in pairs]
    ok = sum(1 for (m, v) in pairs if abs(m - v) <= tol * max(m, 1))
    return {"reads": len(pairs), "measured_mean": round(sum(m for m, _ in pairs) / len(pairs), 1),
            "modelled_mean": round(sum(v for _, v in pairs) / len(pairs), 1),
            "mean_abs_err": round(sum(err) / len(err), 1), "max_abs_err": max(err),
            "tolerance": tol, "within_tolerance": ok}


def load(path: str) -> tuple[list[dict], dict]:
    """Requests + meta from a pcap, or from the JSONL that `requests` wrote from one
    (first line {"meta": ...}), so published request logs replay without the pcap."""
    with open(path, "rb") as fh:
        head = fh.read(1)
    if head == b"{":
        reqs, meta = [], None
        with open(path) as fh:
            for ln in fh:
                j = json.loads(ln)
                if meta is None:
                    if "meta" not in j:
                        raise ValueError(f"{path}: first line is not a meta record")
                    meta = j["meta"]
                else:
                    reqs.append(j)
        if meta is None:
            raise ValueError(f"{path}: empty request log")
        return reqs, meta
    pkts, pstats = read_pcap(path)
    reqs, rstats = requests_of(flows_of(pkts))
    with open(path, "rb") as fh:
        sha = hashlib.sha256(fh.read()).hexdigest()
    meta = {"pcap_sha256": sha, "t0": min((p.ts for p in pkts), default=0.0),
            "t1": max((p.ts for p in pkts), default=0.0), "packets": pstats,
            "parse": dict(sorted(rstats.items()))}
    return reqs, meta


def sampler_stats(samples: list, src: str) -> dict:
    loc = [b[src] for _, b, _ in samples if src in b]
    rem = [r[src] for _, _, r in samples if r.get(src) is not None]
    if not loc:
        return {"src": src, "reads": 0}
    out = {"src": src, "reads": len(loc), "local_mean": round(sum(loc) / len(loc), 1),
           "local_max": max(loc), "local_min": min(loc)}
    if rem:
        out.update({"remote_mean": round(sum(rem) / len(rem), 1), "remote_max": max(rem),
                    "total_max": max(b[src] + (r.get(src) or 0) for _, b, r in samples if src in b)})
    return out


# Per-host budget for the shared docker-gateway entry (README "Budgets"):
BUDGET_LOCAL_MAX = 1000  # Tuning.h:44 minimumGossipBalance: below it the entry is not gossiped
BUDGET_UNITS_PER_S = 100  # sustained charge units/s of all host callers together


def budget_table(paths: list[str]) -> str:
    """Markdown budget table from summarize outputs (JSON files). Only the charged entry
    (default the docker gateway 172.18.0.1) counts; admin callers are never charged."""
    lines = [(f"| run | entry | charged requests/min | busy-second share | charge units/s (budget <= {BUDGET_UNITS_PER_S}) "
              f"| warned / requests | local balance mean / max (budget <= {BUDGET_LOCAL_MAX}) | source of balance | verdict |"),
             "|---|---|---|---|---|---|---|---|---|"]
    for p in paths:
        with open(p) as fh:
            sm = json.load(fh)
        sp = sm.get("sampler") or {}
        src = sp.get("src", "172.18.0.1")
        rows = [r for r in sm["rows"] if r["src"] == src]
        req = sum(r["requests"] for r in rows)
        warned = sum(r["warnings"] for r in rows)
        rpm = sum(r["req_per_min"] for r in rows)
        busy = max((r["busy_second_share"] for r in rows), default=0)
        cps = sum(r["charge_per_s"] for r in rows)
        if sp.get("reads", 0) > 0:
            mean, peak, how = sp["local_mean"], sp["local_max"], f"measured ({sp['reads']} reads)"
        else:
            m = sm.get("model", {}).get(src, {})
            mean, peak, how = m.get("modelled_mean", 0), m.get("modelled_peak", 0), "model (no charged requests)" if not req else "model"
        ok = warned == 0 and cps <= BUDGET_UNITS_PER_S and peak <= BUDGET_LOCAL_MAX
        lines.append(
            f"| {sm.get('label')} | {src} | {rpm:.1f} | {busy:.3f} | {cps:.1f} | {warned} / {req} "
            f"| {mean} / {peak} | {how} | {'WITHIN' if ok else 'OVER'} |")
    return "\n".join(lines) + "\n"


def ladder_table(d: str) -> str:
    """Markdown table of ladder-run.sh step files (step-NN-METHOD-RATE.jsonl) in dir d."""
    import glob
    import os
    lines = [("| step | method | target req/s | sent | achieved req/s | warned | first warned # "
              "| model warned | model first # | slowDown | disconnect | other errors | p50 ms | p95 ms | end |"),
             "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for f in sorted(glob.glob(os.path.join(d, "step-*.jsonl"))):
        _, n, method, rate = os.path.basename(f)[:-6].split("-", 3)
        q, end = [], None
        with open(f) as fh:
            for ln in fh:
                j = json.loads(ln)
                if "event" in j:
                    end = j
                else:
                    q.append(j)
        lat = sorted(x["latency_ms"] for x in q if x.get("latency_ms") is not None)
        ach = (len(q) - 1) / (q[-1]["t"] - q[0]["t"]) if len(q) > 1 and q[-1]["t"] > q[0]["t"] else None
        warned = [i for i, x in enumerate(q) if x.get("warning") == "load"]
        errs = Counter(x.get("error") for x in q if x.get("error"))
        other = sum(v for k, v in errs.items() if k not in ("slowDown", "disconnect"))
        mod = model_balance([{"ts": x["t"], "src": "ladder", "charge": charge(method)} for x in q],
                            q[0]["t"] if q else 0.0, q[-1]["t"] if q else 0.0).get("ladder", {})
        mfirst = mod.get("first_warned_request") or "-"
        mwarned = mod.get("requests_warned_modelled", 0)
        endtxt = (end or {}).get("event", "none")
        if end and end.get("reason"):
            endtxt += f" ({end['reason']})"
        lines.append(
            f"| {n} | {method} | {rate} | {len(q)} | {ach:.2f} | {len(warned)} | "
            f"{warned[0] + 1 if warned else '-'} | {mwarned} | {mfirst} | {errs.get('slowDown', 0)} | "
            f"{errs.get('disconnect', 0)} | {other} | {pct(lat, 50)} | {pct(lat, 95)} | {endtxt} |" if ach is not None else
            f"| {n} | {method} | {rate} | {len(q)} | - | {len(warned)} | - | {mwarned} | {mfirst} | {errs.get('slowDown', 0)} | "
            f"{errs.get('disconnect', 0)} | {other} | {pct(lat, 50)} | {pct(lat, 95)} | {endtxt} |")
    return "\n".join(lines) + "\n"


def summarize(path: str, label: str | None = None, samples_path: str | None = None,
              src: str = "172.18.0.1", tol: float = 0.15) -> dict:
    reqs, meta = load(path)
    sha, t0, t1 = meta["pcap_sha256"], meta["t0"], meta["t1"]
    pstats, rstats = meta["packets"], meta["parse"]
    minutes = max((t1 - t0) / 60.0, 1e-9)
    groups: dict = defaultdict(lambda: {"requests": 0, "charge": 0, "warnings": 0,
                                        "slowdowns": 0, "errors": Counter(), "methods": Counter(),
                                        "latencies": [], "seconds": set()})
    per_min: dict = defaultdict(Counter)
    for r in reqs:
        g = groups[(r["src"], r["port"])]
        g["requests"] += 1
        g["charge"] += r["charge"]
        g["methods"][r["method"] or "<unparsed>"] += 1
        if r["warning"] == "load":
            g["warnings"] += 1
        if r["error"] == "slowDown":
            g["slowdowns"] += 1
        elif r["error"]:
            g["errors"][r["error"]] += 1
        if r["latency_ms"] is not None:
            g["latencies"].append(r["latency_ms"])
        if r["ts"] is not None:
            g["seconds"].add(math.floor(r["ts"]))
        if r["ts"] is not None:
            per_min[int((r["ts"] - t0) // 60)][r["src"]] += 1
    rows = []
    for (addr, port), g in sorted(groups.items()):
        lat = sorted(g["latencies"])
        rows.append({
            "src": addr, "port": port, "requests": g["requests"],
            "req_per_min": round(g["requests"] / minutes, 3),
            # share of seconds with >= 1 request: with the entry at/above the warn threshold
            # each such second adds feeWarning (4000), so this decides whether it can recover
            "busy_second_share": round(len(g["seconds"]) / max(minutes * 60, 1), 4),
            "charge_total": g["charge"], "charge_per_s": round(g["charge"] / (minutes * 60), 3),
            "warnings": g["warnings"], "slowdowns": g["slowdowns"],
            "errors": dict(sorted(g["errors"].items())),
            "methods": dict(sorted(g["methods"].items())),
            "latency_ms_p50": pct(lat, 50), "latency_ms_p95": pct(lat, 95),
        })
    samples = [x for x in load_samples(samples_path) if t0 <= x[0] <= t1] if samples_path else []
    init = {src: (samples[0][0], samples[0][1][src])} if samples and src in samples[0][1] else None
    rem = {src: [(t, r.get(src, 0)) for t, _, r in samples]} if samples else None
    model = model_balance(reqs, t0, t1, {src: [t for t, _, _ in samples[1:]]} if samples else None,
                          init, rem)
    return {
        "label": label, "pcap_sha256": sha,
        "start": iso(t0), "end": iso(t1), "duration_s": round(t1 - t0, 3),
        "packets": pstats, "parse": rstats,
        "requests_total": len(reqs), "rows": rows,
        "per_minute": {str(k): dict(sorted(v.items())) for k, v in sorted(per_min.items())},
        "model": model,
        "reconcile": reconcile(model, samples, src, tol) if samples else None,
        "sampler": sampler_stats(samples, src) if samples else None,
        "thresholds": {"warn": WARN_THRESHOLD, "drop": DROP_THRESHOLD, "decay_window_s": DECAY_WINDOW},
    }


def pct(vals: list, p: int):
    if not vals:
        return None
    k = max(0, math.ceil(p / 100 * len(vals)) - 1)
    return round(vals[k], 3)


def iso(t: float) -> str:
    import time
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + f".{int((t % 1) * 1000):03d}Z"


def whatif(path: str, samples_path: str, src: str, method: str, keep_every: int,
           remote_zero: bool = False) -> dict:
    """Replay the capture with only every keep_every-th `method` request of src kept
    (e.g. a poller slowed from 1 s to 3 s) from the first sampler read on, and report
    the modelled balance with and without the change. remote_zero drops the gossiped
    remote part (what the other host would export once its own entry falls below 1000)."""
    reqs, meta = load(path)
    t0, t1 = meta["t0"], meta["t1"]
    samples = [x for x in load_samples(samples_path) if t0 <= x[0] <= t1]
    if not samples or src not in samples[0][1]:
        raise ValueError("no sampler read of the source inside the capture")
    init = {src: (samples[0][0], samples[0][1][src])}
    rem = None if remote_zero else {src: [(t, r.get(src, 0)) for t, _, r in samples]}
    kept, i = [], 0
    for r in reqs:
        if r["src"] == src and r["method"] == method:
            i += 1
            if i % keep_every:
                continue
        kept.append(r)
    out = {}
    for name, rr in (("as_measured", reqs), ("changed", kept)):
        m = model_balance(rr, t0, t1, None, init, rem)[src]
        mins = max((t1 - samples[0][0]) / 60, 1e-9)
        out[name] = {"requests_per_min": round(m["requests"] / mins, 2),
                     "modelled_mean": m["modelled_mean"], "modelled_peak": m["modelled_peak"],
                     "requests_warned_modelled": m["requests_warned_modelled"]}
    out["change"] = {"src": src, "method": method, "keep_every": keep_every, "remote_zero": remote_zero}
    return out


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("summarize")
    s.add_argument("pcap")
    s.add_argument("--label")
    s.add_argument("--samples", help="balance-sampler.sh log to reconcile the model against")
    s.add_argument("--src", default="172.18.0.1", help="entry to reconcile (default docker gateway)")
    s.add_argument("--tol", type=float, default=0.15, help="relative tolerance per read")
    r = sub.add_parser("requests")
    r.add_argument("pcap")
    lt = sub.add_parser("ladder")
    lt.add_argument("dir")
    b = sub.add_parser("budget")
    b.add_argument("summaries", nargs="+")
    w = sub.add_parser("whatif")
    w.add_argument("pcap")
    w.add_argument("--samples", required=True)
    w.add_argument("--src", default="172.18.0.1")
    w.add_argument("--method", default="server_info")
    w.add_argument("--keep-every", type=int, default=3)
    w.add_argument("--remote-zero", action="store_true")
    a = ap.parse_args(argv)
    try:
        if a.cmd == "summarize":
            json.dump(summarize(a.pcap, a.label, a.samples, a.src, a.tol), sys.stdout, indent=1, sort_keys=True)
            sys.stdout.write("\n")
        elif a.cmd == "ladder":
            sys.stdout.write(ladder_table(a.dir))
        elif a.cmd == "budget":
            sys.stdout.write(budget_table(a.summaries))
        elif a.cmd == "whatif":
            json.dump(whatif(a.pcap, a.samples, a.src, a.method, a.keep_every, a.remote_zero),
                      sys.stdout, indent=1, sort_keys=True)
            sys.stdout.write("\n")
        elif a.cmd == "requests":
            reqs, meta = load(a.pcap)
            sys.stdout.write(json.dumps({"meta": meta}, sort_keys=True) + "\n")
            for q in reqs:
                sys.stdout.write(json.dumps(q, sort_keys=True) + "\n")
    except (OSError, ValueError) as e:
        print(f"rpcbudget: {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
