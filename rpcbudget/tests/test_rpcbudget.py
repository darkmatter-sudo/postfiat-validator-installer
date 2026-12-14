"""Unit tests for rpcbudget.py (stdlib unittest; run: python3 -m unittest discover -s tests)."""

from __future__ import annotations

import json
import os
import struct
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))

import rpcbudget as rb

FIX = os.path.join(HERE, "fixtures")


# ------------------------------------------------------------- synthetic pcap builder

def _ip4(a: str) -> bytes:
    return bytes(int(x) for x in a.split("."))


def frame(src, sport, dst, dport, seq, payload=b"", flags=0x18):
    tcp = struct.pack(">HHIIBBHHH", sport, dport, seq, 0, 5 << 4, flags, 65535, 0, 0) + payload
    ip = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 20 + len(tcp), 0, 0, 64, 6, 0, _ip4(src), _ip4(dst)) + tcp
    sll2 = struct.pack(">HHIHBB8s", 0x0800, 0, 1, 1, 0, 6, b"\0" * 8)
    return sll2 + ip


def write_pcap(path, frames):
    with open(path, "wb") as fh:
        fh.write(struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 262144, 276))
        for ts, fr in frames:
            fh.write(struct.pack("<IIII", int(ts), round((ts % 1) * 1e6), len(fr), len(fr)))
            fh.write(fr)


def http_req(method, params=None):
    body = json.dumps({"method": method, "params": [params or {}]}).encode()
    return b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n" % len(body) + body


def http_resp(result):
    body = json.dumps({"result": result}).encode()
    return b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(body) + body


def exchange(t, client, cport, req, resp, server="172.18.0.2", port=5005, split=None):
    """SYN, request (optionally split in two segments), response."""
    out = [(t, frame(client, cport, server, port, 1000, b"", 0x02))]
    if split:
        out += [(t + 0.001, frame(client, cport, server, port, 1001, req[:split])),
                (t + 0.002, frame(client, cport, server, port, 1001 + split, req[split:]))]
    else:
        out.append((t + 0.001, frame(client, cport, server, port, 1001, req)))
    out.append((t + 0.004, frame(server, port, client, cport, 5000, resp)))
    return out


def ws_client_frame(obj, key=b"\x11\x22\x33\x44"):
    pl = json.dumps(obj).encode()
    masked = bytes(c ^ key[i % 4] for i, c in enumerate(pl))
    assert len(pl) < 126
    return bytes([0x81, 0x80 | len(pl)]) + key + masked


def ws_server_frame(obj):
    pl = json.dumps(obj).encode()
    hdr = bytes([0x81, len(pl)]) if len(pl) < 126 else bytes([0x81, 126]) + struct.pack(">H", len(pl))
    return hdr + pl


class Base(unittest.TestCase):
    def pcap(self, frames):
        fd, path = tempfile.mkstemp(suffix=".pcap")
        os.close(fd)
        self.addCleanup(os.unlink, path)
        write_pcap(path, frames)
        return path


class TestCharges(unittest.TestCase):
    def test_reference_medium_heavy(self):
        self.assertEqual(rb.charge("server_info"), 20)
        self.assertEqual(rb.charge("account_tx"), 400)
        self.assertEqual(rb.charge("gateway_balances"), 3000)
        self.assertEqual(rb.charge(None), 100)

    def test_ledger_full_is_heavy_binary_medium(self):
        self.assertEqual(rb.charge("ledger", {"ledger_index": "validated"}), 20)
        self.assertEqual(rb.charge("ledger", {"full": True}), 3000)
        self.assertEqual(rb.charge("ledger", {"accounts": True, "binary": True}), 400)


class TestDecay(unittest.TestCase):
    def test_whole_seconds_only(self):
        s = rb.Sample(0.0)
        s.add(3200, 0.0)  # m = 3200 -> 100
        self.assertEqual(s.value(0.9), 100)  # < 1 s: no decay, but the clock moves to 0.9
        self.assertEqual(s.value(1.8), 100)  # 0.9 s since last touch: still none
        self.assertEqual(s.value(2.8), 96)  # one whole second: 3200 - 100 = 3100 -> 96

    def test_touches_under_a_second_never_decay(self):
        s = rb.Sample(0.0)
        for i in range(1, 600):
            s.add(20, i * 0.5)
        self.assertEqual(s.value(299.5), 599 * 20 // 32)

    def test_reset_after_four_windows(self):
        s = rb.Sample(0.0)
        s.add(32000, 0.0)
        self.assertEqual(s.value(129.0), 0)

    def test_model_counts_warned_requests(self):
        reqs = [{"ts": 1000 + i * 0.1, "src": "a", "charge": 400} for i in range(3000)]
        m = rb.model_balance(reqs, 1000.0, 1300.0)["a"]
        self.assertEqual(m["requests"], 3000)
        self.assertGreater(m["requests_warned_modelled"], 0)
        self.assertGreaterEqual(m["modelled_peak"], rb.WARN_THRESHOLD)

    def test_at_most_one_warning_per_clock_tick(self):
        # 10 req/s from an entry that starts above the threshold: <= 1 warning per second
        reqs = [{"ts": 2000 + i * 0.1, "src": "a", "charge": 20} for i in range(100)]
        m = rb.model_balance(reqs, 2000.0, 2010.0, init={"a": (1999.5, 9000)})["a"]
        self.assertLessEqual(m["requests_warned_modelled"], 10)
        self.assertGreater(m["requests_warned_modelled"], 0)

    def test_warning_fee_feedback_and_remote(self):
        # 1.5 req/s of 20-unit calls: alone it stays far below 5000 ...
        reqs = [{"ts": 3000 + i / 1.5, "src": "a", "charge": 20} for i in range(5400)]
        alone = rb.model_balance(reqs, 3000.0, 6600.0, init={"a": (2999.0, 0)})["a"]
        self.assertEqual(alone["requests_warned_modelled"], 0)
        # ... but once local + remote reaches 5000, every tick adds feeWarning (4000) and the
        # entry holds itself above the threshold for as long as the callers keep polling
        hot = rb.model_balance(reqs, 3000.0, 6600.0, init={"a": (2999.0, 8000)},
                               remote={"a": [(0.0, 2700)]})["a"]
        self.assertGreater(hot["modelled_mean"], rb.WARN_THRESHOLD - 2700)
        self.assertGreater(hot["requests_warned_modelled"], 2000)

    def test_clock_jitter_loses_decay_steps(self):
        # touched every tick, a deterministic share of ticks reads < 1 s apart -> no decay
        s = rb.Sample(rb.clock(100.0))
        s.m = 32000 * 32
        for k in range(101, 133):
            s.value(rb.clock(k + 0.5))
        lost = 32  # if every tick decayed, m would be 32000*32*(31/32)^32
        self.assertGreater(s.value(rb.clock(133.5)), int(32000 * (31 / 32) ** lost))

    def test_clock_is_deterministic(self):
        self.assertEqual(rb.clock(12345.7), rb.clock(12345.2))
        self.assertEqual(math_floor(rb.clock(12345.7)), 12345)


def math_floor(x):
    import math
    return math.floor(x)


class TestHttp(Base):
    def test_requests_methods_warnings(self):
        fr = []
        fr += exchange(100.0, "172.18.0.1", 40000, http_req("server_info"), http_resp({"status": "success"}))
        fr += exchange(100.5, "172.18.0.1", 40002, http_req("account_tx", {"account": "r1"}),
                       http_resp({"status": "success", "warning": "load"}), split=30)
        fr += exchange(101.0, "127.0.0.1", 40004, http_req("peers"), http_resp({"status": "success"}))
        s = rb.summarize(self.pcap(fr))
        rows = {(r["src"], r["port"]): r for r in s["rows"]}
        self.assertEqual(s["requests_total"], 3)
        host = rows[("172.18.0.1", 5005)]
        self.assertEqual(host["methods"], {"account_tx": 1, "server_info": 1})
        self.assertEqual(host["warnings"], 1)
        self.assertEqual(host["charge_total"], 420)
        self.assertEqual(rows[("127.0.0.1", 5005)]["warnings"], 0)

    def test_slowdown_and_missing_response(self):
        fr = exchange(10.0, "172.18.0.9", 1, http_req("tx", {"transaction": "AB"}),
                      http_resp({"status": "error", "error": "slowDown"}))
        fr += [(11.0, frame("172.18.0.9", 2, "172.18.0.2", 5005, 1, b"", 0x02)),
               (11.001, frame("172.18.0.9", 2, "172.18.0.2", 5005, 2, http_req("fee")))]
        s = rb.summarize(self.pcap(fr))
        row = s["rows"][0]
        self.assertEqual(row["slowdowns"], 1)
        self.assertEqual(row["errors"], {"no_response": 1})
        self.assertEqual(s["parse"]["http_no_response"], 1)

    def test_retransmission_counted_once(self):
        fr = exchange(5.0, "172.18.0.1", 9, http_req("fee"), http_resp({"status": "success"}))
        fr.insert(2, (5.0015, frame("172.18.0.1", 9, "172.18.0.2", 5005, 1001, http_req("fee"))))
        self.assertEqual(rb.summarize(self.pcap(fr))["requests_total"], 1)

    def test_keepalive_two_requests_one_flow(self):
        a, b = http_req("server_info"), http_req("ledger", {"ledger_index": "validated"})
        ra, rbody = http_resp({"status": "success"}), http_resp({"status": "success"})
        fr = [(1.0, frame("172.18.0.1", 7, "172.18.0.2", 5005, 1, b"", 0x02)),
              (1.1, frame("172.18.0.1", 7, "172.18.0.2", 5005, 2, a)),
              (1.2, frame("172.18.0.2", 5005, "172.18.0.1", 7, 50, ra)),
              (1.3, frame("172.18.0.1", 7, "172.18.0.2", 5005, 2 + len(a), b)),
              (1.4, frame("172.18.0.2", 5005, "172.18.0.1", 7, 50 + len(ra), rbody))]
        s = rb.summarize(self.pcap(fr))
        self.assertEqual(s["rows"][0]["methods"], {"ledger": 1, "server_info": 1})
        self.assertEqual(s["rows"][0]["latency_ms_p50"], 100.0)


class TestWebSocket(Base):
    def test_masked_client_frames_and_stream_messages(self):
        up = b"GET / HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        ok = b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n"
        c = up + ws_client_frame({"id": 1, "command": "server_info"}) + ws_client_frame({"id": 2, "command": "subscribe"})
        s = ok + ws_server_frame({"id": 1, "type": "response", "result": {}, "warning": "load"}) \
            + ws_server_frame({"type": "ledgerClosed"}) + ws_server_frame({"id": 2, "type": "response", "result": {}})
        fr = [(1.0, frame("172.18.0.1", 8, "172.18.0.2", 6006, 1, b"", 0x02)),
              (1.1, frame("172.18.0.1", 8, "172.18.0.2", 6006, 2, c)),
              (1.2, frame("172.18.0.2", 6006, "172.18.0.1", 8, 9, s))]
        out = rb.summarize(self.pcap(fr))
        row = out["rows"][0]
        self.assertEqual(row["methods"], {"server_info": 1, "subscribe": 1})
        self.assertEqual(row["warnings"], 1)
        self.assertEqual(row["charge_total"], 420)
        self.assertEqual(out["parse"]["ws_stream_messages"], 1)

    def test_wss_counted_as_records_only(self):
        rec = b"\x17\x03\x03\x00\x05hello"
        fr = [(1.0, frame("172.18.0.1", 9, "172.18.0.2", 6005, 1, rec + rec)),
              (1.1, frame("172.18.0.2", 6005, "172.18.0.1", 9, 1, rec))]
        out = rb.summarize(self.pcap(fr))
        self.assertEqual(out["requests_total"], 0)
        self.assertEqual(out["parse"]["wss_records_c2s"], 2)


class TestRealCaptures(unittest.TestCase):
    """Two flows cut from a real 60 s capture on the validator (2026-12-14T19:11Z,
    `tcpdump -r dry.pcap -w ... 'tcp port N'`): the histarchive follower asking `ledger`
    through docker-proxy, once answered with "warning": "load" and once without."""

    def one(self, name):
        s = rb.summarize(os.path.join(FIX, name))
        self.assertEqual(s["requests_total"], 1)
        self.assertEqual(s["packets"]["linktype"], 276)
        row = s["rows"][0]
        self.assertEqual((row["src"], row["port"], row["methods"]), ("172.18.0.1", 5005, {"ledger": 1}))
        self.assertEqual(row["charge_total"], 20)
        self.assertEqual(row["errors"], {})
        return row

    def test_warning_control(self):
        self.assertEqual(self.one("real-ledger-warned.pcap")["warnings"], 1)

    def test_clean_control(self):
        self.assertEqual(self.one("real-ledger-clean.pcap")["warnings"], 0)

    def test_request_log_replays_identically(self):
        path = os.path.join(FIX, "real-ledger-warned.pcap")
        reqs, meta = rb.load(path)
        fd, jl = tempfile.mkstemp(suffix=".jsonl")
        with os.fdopen(fd, "w") as fh:
            fh.write(json.dumps({"meta": meta}, sort_keys=True) + "\n")
            for q in reqs:
                fh.write(json.dumps(q, sort_keys=True) + "\n")
        self.addCleanup(os.unlink, jl)
        self.assertEqual(rb.summarize(path), rb.summarize(jl))


class TestInputs(Base):
    def test_not_a_pcap_exit_2(self):
        fd, path = tempfile.mkstemp()
        os.write(fd, b"x" * 40)
        os.close(fd)
        self.addCleanup(os.unlink, path)
        self.assertEqual(rb.main(["summarize", path]), 2)

    def test_missing_file_exit_2(self):
        self.assertEqual(rb.main(["summarize", "/nonexistent/x.pcap"]), 2)

    def test_empty_capture(self):
        s = rb.summarize(self.pcap([]))
        self.assertEqual(s["requests_total"], 0)
        self.assertEqual(s["rows"], [])


class TestBudgetAndLadder(unittest.TestCase):
    def tmp(self, name, text):
        d = tempfile.mkdtemp()
        self.addCleanup(lambda: [os.unlink(os.path.join(d, f)) for f in os.listdir(d)] and os.rmdir(d))
        path = os.path.join(d, name)
        with open(path, "w") as fh:
            fh.write(text)
        return path

    def samples(self, with_remote):
        rows = []
        for i, loc in enumerate((100, 300, 200)):
            e = {"local": loc, "type": "inbound"}
            if with_remote:
                e["remote"] = 7
            rows.append(json.dumps({"ts": f"2026-01-01T00:00:{i:02d}Z", "entries": {"172.18.0.1": e}}))
        return self.tmp("b.log", "SAMPLER_START x\n" + "\n".join(rows) + "\nSAMPLER_END x\n")

    def test_local_only_log_has_no_remote_stats(self):
        st = rb.sampler_stats(rb.load_samples(self.samples(False)), "172.18.0.1")
        self.assertEqual((st["reads"], st["local_mean"], st["local_max"]), (3, 200.0, 300))
        self.assertNotIn("remote_mean", st)
        st = rb.sampler_stats(rb.load_samples(self.samples(True)), "172.18.0.1")
        self.assertEqual((st["remote_mean"], st["total_max"]), (7.0, 307))

    def test_missing_remote_models_as_zero(self):
        reqs = [{"ts": float(t), "src": "a", "charge": 20} for t in range(10)]
        a = rb.model_balance(reqs, 0.0, 10.0, remote={"a": [(0.0, None)]})
        b = rb.model_balance(reqs, 0.0, 10.0)
        self.assertEqual(a, b)

    def summary(self, label, cps, warned, local_max, reads=3, req=10):
        sm = {"label": label,
              "rows": [{"src": "172.18.0.1", "requests": req, "warnings": warned, "req_per_min": 1.0,
                        "busy_second_share": 0.1, "charge_per_s": cps}],
              "sampler": {"src": "172.18.0.1", "reads": reads, "local_mean": 1, "local_max": local_max},
              "model": {"172.18.0.1": {"modelled_mean": 0, "modelled_peak": 0}}}
        return self.tmp(label + ".json", json.dumps(sm))

    def verdict(self, path):
        return rb.budget_table([path]).splitlines()[2].rsplit("|", 2)[1].strip()

    def test_budget_verdicts(self):
        self.assertEqual(self.verdict(self.summary("ok", 100.0, 0, 1000)), "WITHIN")
        self.assertEqual(self.verdict(self.summary("units", 100.1, 0, 10)), "OVER")
        self.assertEqual(self.verdict(self.summary("warned", 1.0, 1, 10)), "OVER")
        self.assertEqual(self.verdict(self.summary("local", 1.0, 0, 1001)), "OVER")

    def test_budget_without_sampler_uses_model(self):
        p = self.summary("nosampler", 0.0, 0, 0, reads=0, req=0)
        line = rb.budget_table([p]).splitlines()[2]
        self.assertIn("model (no charged requests)", line)
        self.assertTrue(line.endswith("| WITHIN |"))

    def test_ladder_table_counts_warnings_and_errors(self):
        d = tempfile.mkdtemp()
        self.addCleanup(lambda: [os.unlink(os.path.join(d, f)) for f in os.listdir(d)] and os.rmdir(d))
        rows = [{"t": i * 0.5, "latency_ms": 2.0, "status": 200, "error": None,
                 "warning": "load" if i == 3 else None} for i in range(4)]
        rows.append({"t": 2.0, "latency_ms": 2.0, "status": 200, "error": "slowDown", "warning": None})
        with open(os.path.join(d, "step-01-account_tx-2.jsonl"), "w") as fh:
            fh.write("\n".join(json.dumps(r) for r in rows) + "\n")
            fh.write(json.dumps({"event": "aborted", "reason": "slowDown"}) + "\n")
        line = rb.ladder_table(d).splitlines()[2].split("|")
        cells = [c.strip() for c in line[1:-1]]
        self.assertEqual(cells[:7], ["01", "account_tx", "2", "5", "2.00", "1", "4"])
        self.assertEqual(cells[9], "1")  # slowDown
        self.assertEqual(cells[-1], "aborted (slowDown)")


if __name__ == "__main__":
    unittest.main()
