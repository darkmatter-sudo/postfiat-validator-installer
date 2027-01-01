"""pft-digest edge cases, run through the CLI against a stub Prometheus + stub ntfy and stub add-on digests.

  python3 -B -m unittest -v digest/tests/test_digest.py      (from the repo root; TMPDIR must allow exec)
DIGEST_SCRIPT overrides the script under test (used by mutate.py).
"""

import http.server
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.environ.get("DIGEST_SCRIPT") or os.path.join(os.path.dirname(HERE), "pft_digest.py")
PFT_PUSH = os.path.join(os.path.dirname(os.path.dirname(HERE)), "quiet-alerts", "pft-push.sh")
PAGE_SET = os.path.join(os.path.dirname(os.path.dirname(HERE)), "quiet-alerts", "page-set.txt")
DAY1 = 1765522800  # 2025-12-12T07:00:00Z
DAY1_S = "2025-12-12"
DAY2 = DAY1 + 86400


def vec(*samples):
    return {
        "status": "success",
        "data": {"resultType": "vector", "result": [{"metric": m, "value": [DAY1, str(v)]} for m, v in samples]},
    }


def labels(name, host, page=None):
    m = {"alertname": name, "host": host, "alertstate": "firing"}
    if page:
        m["page"] = page
    return m


class Stub(http.server.BaseHTTPRequestHandler):
    """GET /api/v1/query -> answer chosen by query shape; POST /<topic> -> recorded ntfy message."""

    def log_message(self, *a):
        pass

    def do_GET(self):
        st = self.server.st
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).get("query", [""])[0]
        st["queries"].append(q)
        if "offset 1m" in q:
            kind = "starts"
        elif q.startswith("count by"):
            kind = "now"
        else:
            kind = "minutes"
        ans = st["prom"].get(kind, vec())
        code, raw = ans if isinstance(ans, tuple) else (200, json.dumps(ans).encode())
        self.send_response(code)
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        st = self.server.st
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        st["posts"].append({"path": self.path, "headers": dict(self.headers), "body": body})
        self.send_response(st["ntfy_code"])
        self.end_headers()


class DigestTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="pft-digest-test-")
        os.chmod(self.tmp, 0o755)
        self.st = {"queries": [], "posts": [], "prom": {}, "ntfy_code": 200}
        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Stub)
        self.srv.st = self.st
        self.thr = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.thr.start()
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}"
        self.envf = os.path.join(self.tmp, "ntfy.env")
        with open(self.envf, "w") as fh:
            fh.write(f'# test\nNTFY_SERVER="{self.url}"\nNTFY_TOPIC=test-topic\nNTFY_TOKEN=\n')
        self.outbox = os.path.join(self.tmp, "outbox")
        self.state = os.path.join(self.tmp, "state")
        self.argv_log = os.path.join(self.tmp, "argv")
        self.ackf = os.path.join(self.tmp, "ack.tsv")
        self.textdir = os.path.join(self.tmp, "textfile")
        os.mkdir(self.textdir)
        # the page set must be owned by the running uid and not group/other-writable (a checkout may be 664)
        self.page_set = os.path.join(self.tmp, "page-set.real.txt")
        with open(PAGE_SET) as src, open(self.page_set, "w") as dst:
            dst.write(src.read())
        os.chmod(self.page_set, 0o644)

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()
        subprocess.run(["rm", "-rf", self.tmp], check=True)

    def sub(self, name, script):
        path = os.path.join(self.tmp, name)
        with open(path, "w") as fh:
            fh.write(f'#!/bin/bash\necho "$0 $*" >> {self.argv_log}\n{script}\n')
        os.chmod(path, 0o755)
        return path

    def run_cli(self, *args, outbox=True, subs="", now=DAY1, **extra):
        e = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "PROM_URL": self.url,
            "NTFY_ENV": self.envf,
            "STATE_DIR": self.state,
            "SUBDIGESTS": subs,
            "DIGEST_NOW": str(now),
            "ACK_FILE": self.ackf,
            "PAGE_SET": self.page_set,
            "TEXTFILE_DIR": self.textdir,
        }
        # every send goes through the repo's real pft-push to the stub ntfy (POST /<topic>), end to end;
        # outbox=True only keeps the old call signature
        e["PFT_PUSH_BIN"] = PFT_PUSH
        e["PFT_PUSH_STATE"] = os.path.join(self.tmp, "push")
        e.update(extra)
        return subprocess.run(
            [sys.executable, "-I", "-B", SCRIPT, *args],
            check=False,
            capture_output=True,
            text=True,
            env=e,
            timeout=60,
            stdin=subprocess.DEVNULL,
        )

    def sent(self):
        return [
            {"title": m["headers"].get("Title"), "priority": m["headers"].get("Priority"), "body": m["body"]}
            for m in self.st["posts"]
        ]

    def stamp(self):
        try:
            with open(os.path.join(self.state, "digest-last")) as fh:
                return fh.read().strip()
        except FileNotFoundError:
            return None

    def mixed(self):
        self.st["prom"] = {
            "minutes": vec(
                (labels("PFTJobFailed", "validator"), 120),
                (labels("PFTDiskWillFillIn24h", "validator"), 95),
                (labels("PFTNodeNotFull", "validator", "yes"), 40),
            ),
            "starts": vec(
                (labels("PFTJobFailed", "validator"), 3),
                (labels("PFTDiskWillFillIn24h", "validator"), 2),
                (labels("PFTNodeNotFull", "validator", "yes"), 1),
            ),
            "now": vec((labels("PFTDiskWillFillIn24h", "validator"), 1)),
        }

    # --- content -----------------------------------------------------------------------------------------------
    def test_dry_run_sections_order_and_no_side_effects(self):
        self.mixed()
        p = self.run_cli("send", "--dry-run")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = p.stdout.splitlines()
        self.assertEqual(out[0], f"Daily digest {DAY1_S}")
        self.assertEqual(
            out[1:],
            [
                "Digest-only alerts, last 24 h (episodes, minutes firing):",
                "PFTJobFailed on validator: 3x, 120 min",
                "PFTDiskWillFillIn24h on validator: 2x, 95 min, firing now",
                "Paged alerts, last 24 h (already pushed):",
                "PFTNodeNotFull on validator: 1x, 40 min",
            ],
        )
        self.assertEqual(self.sent(), [])
        self.assertIsNone(self.stamp())
        self.assertEqual(self.st["posts"], [])

    def test_queries_exclude_heartbeat_and_use_24h(self):
        self.run_cli("send", "--dry-run")
        self.assertEqual(len(self.st["queries"]), 3)
        for q in self.st["queries"]:
            self.assertIn('alertname!="PFTAlertPipelineWatchdog"', q)
            self.assertIn('alertstate="firing"', q)
        self.assertEqual(sum("[24h:1m]" in q for q in self.st["queries"]), 2)

    def test_alert_firing_all_window_counts_one_episode(self):
        self.st["prom"] = {
            "minutes": vec((labels("PFTImagescanFixableHighCritical", "sentry"), 1440)),
            "now": vec((labels("PFTImagescanFixableHighCritical", "sentry"), 1)),
        }
        p = self.run_cli("send", "--dry-run")
        self.assertIn("PFTImagescanFixableHighCritical on sentry: 1x, 1440 min, firing now", p.stdout)

    def test_host_falls_back_to_instance_then_dash(self):
        self.st["prom"] = {"minutes": vec(({"alertname": "A", "instance": "i:9"}, 1), ({"alertname": "B"}, 2))}
        p = self.run_cli("send", "--dry-run")
        self.assertIn("A on i:9: 1x, 1 min", p.stdout)
        self.assertIn("B on -: 1x, 2 min", p.stdout)

    def test_nothing_to_report_still_one_line(self):
        p = self.run_cli("send")
        self.assertEqual(p.returncode, 0, p.stderr)
        msgs = self.sent()
        self.assertEqual(len(msgs), 1)
        self.assertEqual(
            msgs[0]["body"],
            "Nothing to report: no alert fired in the last 24 h, no script event was spooled and no add-on digest has content.",
        )
        self.assertEqual(msgs[0]["priority"], "low")

    # --- once per UTC day ---------------------------------------------------------------------------------------
    def test_once_per_day_force_and_rollover(self):
        self.mixed()
        self.assertEqual(self.run_cli("send").returncode, 0)
        self.assertEqual(self.stamp(), DAY1_S)
        p = self.run_cli("send", now=DAY1 + 3600)
        self.assertEqual(p.returncode, 0)
        self.assertIn(f"digest: already sent for {DAY1_S}", p.stdout)
        self.assertEqual(len(self.sent()), 1)
        self.assertEqual(self.run_cli("send", "--force").returncode, 0)
        self.assertEqual(len(self.sent()), 2)
        self.assertEqual(self.run_cli("send", now=DAY2).returncode, 0)
        self.assertEqual(len(self.sent()), 3)
        self.assertEqual(self.stamp(), "2025-12-13")

    def test_utc_day_boundary(self):
        # 23:59:59Z on DAY1 is still DAY1 whatever the local zone
        p = self.run_cli("send", "--dry-run", now=DAY1 + 17 * 3600 - 1, TZ="Asia/Tokyo")
        self.assertTrue(p.stdout.startswith(f"Daily digest {DAY1_S}\n"), p.stdout)

    # --- Prometheus failures ------------------------------------------------------------------------------------
    def check_unavailable(self, why):
        p = self.run_cli("send")
        self.assertEqual(p.returncode, 1, why)
        msgs = self.sent()
        self.assertEqual(len(msgs), 1, why)
        self.assertTrue(msgs[0]["body"].startswith("Alert history: UNAVAILABLE (Prometheus "), msgs[0]["body"])
        self.assertNotIn("Nothing to report", msgs[0]["body"])
        self.assertEqual(self.stamp(), DAY1_S, why)

    def test_prometheus_down(self):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        closed = f"http://127.0.0.1:{s.getsockname()[1]}"
        s.close()
        p = self.run_cli("send", "--dry-run", PROM_URL=closed)
        self.assertEqual(p.returncode, 1)
        self.assertIn("Alert history: UNAVAILABLE (Prometheus query failed", p.stdout)

    def test_prometheus_not_json(self):
        self.st["prom"] = {"minutes": (200, b"<html>")}
        self.check_unavailable("not json")

    def test_prometheus_empty_body(self):
        self.st["prom"] = {"minutes": (200, b"")}
        self.check_unavailable("empty")

    def test_prometheus_error_status(self):
        self.st["prom"] = {"starts": {"status": "error", "error": "bad"}}
        self.check_unavailable("status error")

    def test_prometheus_error_status_with_data(self):
        # a vector under a non-success status must not be trusted
        bad = vec((labels("PFTJobFailed", "validator"), 5))
        bad["status"] = "error"
        self.st["prom"] = {"minutes": bad}
        self.check_unavailable("status error with data")

    def test_prometheus_data_not_an_object(self):
        self.st["prom"] = {"now": {"status": "success", "data": ["x"]}}
        self.check_unavailable("data list")

    def test_prometheus_nan_or_negative_value(self):
        for v in ("NaN", "+Inf", "-1"):
            with self.subTest(v=v):
                self.tearDown()
                self.setUp()
                self.st["prom"] = {
                    "minutes": {
                        "status": "success",
                        "data": {"resultType": "vector", "result": [{"metric": {"alertname": "A"}, "value": [0, v]}]},
                    }
                }
                self.check_unavailable(f"value {v}")

    def test_prometheus_http_500(self):
        self.st["prom"] = {"now": (500, b"{}")}
        self.check_unavailable("http 500")

    def test_prometheus_matrix_or_bad_sample(self):
        self.st["prom"] = {"minutes": {"status": "success", "data": {"resultType": "matrix", "result": []}}}
        self.check_unavailable("matrix")

    def test_prometheus_malformed_sample(self):
        self.st["prom"] = {
            "minutes": {"status": "success", "data": {"resultType": "vector", "result": [{"metric": {}}]}}
        }
        self.check_unavailable("malformed sample")

    # --- add-on digests -----------------------------------------------------------------------------------------
    def test_sub_digests(self):
        a = self.sub("pft-authwatch", 'echo "digest: no PFTAuthFailedBurst in the last 24 h, nothing to send"')
        v = self.sub("pft-valwatch", 'printf "Other validators digest X\\nLow nHB111...aaaaa at validator: 3 min\\n"')
        u = self.sub("pft-upstreamwatch", 'echo "digest: already sent for 2025-12-12"')
        p = self.run_cli("send", "--dry-run", subs=f"{a} {v} {u}")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(
            p.stdout.splitlines()[1:],
            [
                "[Other validators digest X]",
                "Low nHB111...aaaaa at validator: 3 min",
                "pft-upstreamwatch: its own digest was already sent today",
            ],
        )
        with open(self.argv_log) as fh:
            calls = [ln.split(" ", 1)[1] for ln in fh.read().splitlines()]
        self.assertEqual(calls, ["digest --dry-run"] * 3)

    def test_sub_digest_failure_missing_and_timeout(self):
        bad = self.sub("pft-valwatch", "echo partial; exit 3")
        slow = self.sub("pft-upstreamwatch", "sleep 30 & wait")
        t0 = time.monotonic()
        p = self.run_cli("send", subs=f"{self.tmp}/pft-authwatch-missing {bad} {slow}", SUB_TIMEOUT="1")
        # the whole process group is killed: the backgrounded sleep 30 must not hold the pipe open
        self.assertLess(time.monotonic() - t0, 15)
        self.assertEqual(p.returncode, 1, p.stderr)
        body = self.sent()[0]["body"].splitlines()
        self.assertEqual(
            body,
            [
                "pft-authwatch-missing: not installed",
                "pft-valwatch: UNAVAILABLE (exit 3)",
                "pft-upstreamwatch: UNAVAILABLE (timed out after 1 s)",
            ],
        )
        self.assertEqual(self.stamp(), DAY1_S)

    def test_missing_sub_digest_alone_is_ok(self):
        p = self.run_cli("send", subs=f"{self.tmp}/nope")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.sent()[0]["body"], "nope: not installed")

    # --- size cap -----------------------------------------------------------------------------------------------
    def test_cap(self):
        rows = [(labels(f"PFTAlert{i:03d}", "validator"), 1000 - i) for i in range(200)]
        self.st["prom"] = {"minutes": vec(*rows)}
        p = self.run_cli("send", MAX_BYTES="1000")
        self.assertEqual(p.returncode, 0, p.stderr)
        body = self.sent()[0]["body"]
        self.assertLessEqual(len(body.encode()), 1000)
        lines = body.splitlines()
        self.assertRegex(lines[-1], r"^\.\.\. \d+ more line\(s\) cut \(limit 1000 bytes\)$")
        cut = int(lines[-1].split()[1])
        self.assertEqual(len(lines) - 1 + cut, 201)  # header + 200 rows
        self.assertEqual(lines[1], "PFTAlert000 on validator: 1x, 1000 min")

    def test_no_cap_marker_when_it_fits(self):
        self.mixed()
        self.run_cli("send", MAX_BYTES="3800")
        self.assertNotIn("cut (limit", self.sent()[0]["body"])

    # --- ntfy config and delivery -------------------------------------------------------------------------------
    def test_env_not_owned_refused(self):
        self.mixed()
        p = self.run_cli("send", NTFY_ENV="/etc/passwd")
        self.assertEqual(p.returncode, 2)
        self.assertIn("is not owned by uid", p.stderr)
        self.assertEqual(self.sent(), [])
        self.assertIsNone(self.stamp())
        self.assertEqual(self.st["queries"], [])

    def test_env_missing_or_incomplete(self):
        p = self.run_cli("send", NTFY_ENV=os.path.join(self.tmp, "absent.env"))
        self.assertEqual((p.returncode, "not found" in p.stderr), (2, True))
        with open(self.envf, "w") as fh:
            fh.write(f"NTFY_SERVER={self.url}\nNTFY_TOPIC=\n")
        p = self.run_cli("send")
        self.assertEqual((p.returncode, "NTFY_SERVER/NTFY_TOPIC not set" in p.stderr), (2, True))
        self.assertEqual(self.sent(), [])
        self.assertIsNone(self.stamp())

    def test_dry_run_needs_no_env(self):
        p = self.run_cli("send", "--dry-run", NTFY_ENV="/etc/passwd")
        self.assertEqual(p.returncode, 0, p.stderr)

    def test_real_post_headers_and_token(self):
        self.mixed()
        with open(self.envf, "w") as fh:
            fh.write(f"NTFY_SERVER='{self.url}/'\nNTFY_TOPIC=\"test-topic\"\nNTFY_TOKEN=tk_dummy\n")
        p = self.run_cli("send", outbox=False)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(len(self.st["posts"]), 1)
        post = self.st["posts"][0]
        self.assertEqual(post["path"], "/test-topic")
        self.assertEqual(post["headers"]["Title"], f"Daily digest {DAY1_S}")
        self.assertEqual(post["headers"]["Priority"], "low")
        self.assertEqual(post["headers"]["Authorization"], "Bearer tk_dummy")
        self.assertIn("PFTJobFailed on validator: 3x, 120 min", post["body"])
        self.assertEqual(self.stamp(), DAY1_S)

    def test_no_token_no_auth_header(self):
        self.run_cli("send", outbox=False)
        self.assertNotIn("Authorization", self.st["posts"][0]["headers"])

    def test_ntfy_failure_no_stamp(self):
        self.st["ntfy_code"] = 500
        p = self.run_cli("send", outbox=False)
        self.assertEqual(p.returncode, 1)
        self.assertIn("ntfy send failed", p.stderr)
        self.assertIsNone(self.stamp())

    # --- pft-push digest spool (quiet-alerts part 2) ---------------------------------------------------------------
    def spool_add(self, state, t, source, title, msg, host="validator"):
        e = {"PATH": os.environ.get("PATH", ""), "PFT_PUSH_STATE": state, "PFT_PUSH_NOW": str(t), "PFT_PUSH_HOST": host}
        subprocess.run(
            ["bash", PFT_PUSH, "digest", "--source", source, title, msg], env=e, check=True, capture_output=True
        )

    def spool_lines(self, state):
        f = os.path.join(state, "spool.tsv")
        if not os.path.exists(f):
            return []
        with open(f) as fh:
            return fh.read().splitlines()

    def peer(self, rc=None):
        """SPOOL_PULL_SSH stub: drops `sudo -n pft-push` and runs the real pft-push on the peer's state dir."""
        st = os.path.join(self.tmp, "peer-push")
        body = f"exit {rc}" if rc is not None else f'shift 3; PFT_PUSH_STATE={st} exec bash {PFT_PUSH} "$@"'
        path = os.path.join(self.tmp, "peer-ssh")
        with open(path, "w") as fh:
            fh.write(f'#!/bin/bash\necho "$*" >> {self.tmp}/peer-argv\n{body}\n')
        os.chmod(path, 0o755)
        return path, st

    def test_spool_section_both_hosts_sorted_then_trimmed(self):
        local = os.path.join(self.tmp, "push")
        ssh, peer = self.peer()
        self.spool_add(local, DAY1 - 3600, "maint", "[MAINT] start validator", "patch reboot")
        self.spool_add(peer, DAY1 - 7200, "watchdog", "pft-watchdog LAGGING", "lag 75 s", host="sentry")
        self.spool_add(local, DAY1, "integrity", "same second as the run", "kept for tomorrow")
        p = self.run_cli("send", SPOOL_PULL_SSH=ssh, SPOOL_PEER_LABEL="sentry")
        self.assertEqual(p.returncode, 0, p.stderr)
        body = self.sent()[0]["body"].splitlines()
        i = body.index("Spooled script events (2, not pushed):")
        self.assertEqual(
            body[i + 1 : i + 3],
            [
                "  12-12 05:00Z sentry watchdog: pft-watchdog LAGGING - lag 75 s",
                "  12-12 06:00Z validator maint: [MAINT] start validator - patch reboot",
            ],
        )
        self.assertNotIn("same second", "\n".join(body))
        self.assertEqual(len(self.spool_lines(local)), 1)  # only the line at DAY1 is left
        self.assertIn("kept for tomorrow", self.spool_lines(local)[0])
        self.assertEqual(self.spool_lines(peer), [])
        with open(os.path.join(self.tmp, "peer-argv")) as fh:
            argv = fh.read().splitlines()
        self.assertEqual(
            argv, [f"sudo -n pft-push spool show --until {DAY1 - 1}", f"sudo -n pft-push spool trim --until {DAY1 - 1}"]
        )

    def test_spool_kept_when_send_fails(self):
        local = os.path.join(self.tmp, "push")
        self.spool_add(local, DAY1 - 60, "maint", "[MAINT] end validator", "done")
        self.st["ntfy_code"] = 500
        p = self.run_cli("send")
        self.assertEqual(p.returncode, 1)
        self.assertEqual(len(self.spool_lines(local)), 1)
        self.assertIsNone(self.stamp())

    def test_spool_dry_run_shows_and_keeps(self):
        local = os.path.join(self.tmp, "push")
        self.spool_add(local, DAY1 - 60, "alertpath", "[alertpath] DEGRADED", "Alertmanager unreachable")
        p = self.run_cli("send", "--dry-run")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("validator alertpath: [alertpath] DEGRADED - Alertmanager unreachable", p.stdout)
        self.assertEqual(len(self.spool_lines(local)), 1)

    def test_peer_spool_unavailable_still_sends_and_exits_1(self):
        local = os.path.join(self.tmp, "push")
        ssh, _ = self.peer(rc=255)
        self.spool_add(local, DAY1 - 60, "maint", "[MAINT] end validator", "done")
        p = self.run_cli("send", SPOOL_PULL_SSH=ssh, SPOOL_PEER_LABEL="sentry")
        self.assertEqual(p.returncode, 1)
        body = self.sent()[0]["body"]
        self.assertIn("Spooled events (sentry): UNAVAILABLE (pft-push spool show exit 255)", body)
        self.assertIn("[MAINT] end validator - done", body)
        self.assertEqual(self.spool_lines(local), [])  # this host's spool was delivered and trimmed
        self.assertIn("spool trim failed (sentry: exit 255)", p.stderr)
        self.assertEqual(self.stamp(), DAY1_S)

    def test_pft_push_missing_is_a_send_failure(self):
        p = self.run_cli("send", PFT_PUSH_BIN=os.path.join(self.tmp, "no-push"))
        self.assertEqual(p.returncode, 1)
        self.assertIn("ntfy send failed", p.stderr)
        self.assertIsNone(self.stamp())

    def test_bad_args_and_settings(self):
        self.assertEqual(self.run_cli("send", "--bogus").returncode, 2)
        self.assertEqual(self.run_cli("nope").returncode, 2)
        self.assertEqual(self.run_cli("send", "--dry-run", MAX_BYTES="x").returncode, 2)
        self.assertEqual(self.run_cli("send", "--dry-run", SUB_TIMEOUT="x").returncode, 2)
        self.assertEqual(self.sent(), [])

    # --- acknowledgements (ack.tsv) -----------------------------------------------------------------------------
    def ack(self, *rows, mode=0o644):
        with open(self.ackf, "w") as fh:
            fh.write("# alertname\thost\texpires\treason\n")
            for r in rows:
                fh.write(r if isinstance(r, str) else "\t".join(r))
                fh.write("\n")
        os.chmod(self.ackf, mode)

    def chronic(self):
        """PFTJobFailed fired the whole window (no start inside it), PFTDiskWillFillIn24h started twice, one page."""
        self.st["prom"] = {
            "minutes": vec(
                (labels("PFTJobFailed", "validator"), 1440),
                (labels("PFTJobFailed", "sentry"), 1440),
                (labels("PFTDiskWillFillIn24h", "validator"), 95),
                (labels("PFTNodeNotFull", "validator", "yes"), 40),
            ),
            "starts": vec(
                (labels("PFTDiskWillFillIn24h", "validator"), 2),
                (labels("PFTNodeNotFull", "validator", "yes"), 1),
            ),
            "now": vec((labels("PFTJobFailed", "validator"), 1), (labels("PFTJobFailed", "sentry"), 1)),
        }

    def textfile(self):
        try:
            with open(os.path.join(self.textdir, "pft_digest_ack.prom")) as fh:
                return fh.read()
        except FileNotFoundError:
            return None

    def test_ack_hides_chronic_alert_and_lists_it_last(self):
        self.chronic()
        self.ack(("PFTJobFailed", "validator", "2025-12-22T07:00Z", "known: upstream feed job, fix pending"))
        p = self.run_cli("send", "--dry-run", subs=self.sub("pft-x", 'echo "[X digest]"; echo "x line"'))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(
            p.stdout.splitlines()[1:],
            [
                "Digest-only alerts, last 24 h (episodes, minutes firing):",
                "PFTJobFailed on sentry: 1x, 1440 min, firing now",
                "PFTDiskWillFillIn24h on validator: 2x, 95 min",
                "Paged alerts, last 24 h (already pushed):",
                "PFTNodeNotFull on validator: 1x, 40 min",
                "[[X digest]]",
                "x line",
                "Acknowledged chronic alerts (1, not listed above; ack.tsv):",
                (
                    "PFTJobFailed on validator: 1x, 1440 min, firing now - ack until 2025-12-22T07:00Z (10.0 d):"
                    " known: upstream feed job, fix pending"
                ),
            ],
        )
        self.assertIsNone(self.textfile())  # a dry run writes no textfile

    def test_ack_on_alert_that_started_again_keeps_it_in_the_lead(self):
        self.chronic()
        self.ack(("PFTDiskWillFillIn24h", "validator", "2025-12-20T00:00Z", "r"))
        out = self.run_cli("send", "--dry-run").stdout.splitlines()
        self.assertEqual(out[4], "PFTDiskWillFillIn24h on validator: 2x, 95 min")
        self.assertFalse([ln for ln in out if ln.startswith(("Acknowledged", "Stale"))], out)

    def test_ack_matches_alertname_and_host_exactly(self):
        self.chronic()
        self.ack(
            ("PFTJobFailed", "Validator", "2025-12-20T00:00Z", "case differs"),
            ("PFTJobFaile", "sentry", "2025-12-20T00:00Z", "prefix of the name"),
            ("PFTJobFailed", "sentr", "2025-12-20T00:00Z", "prefix of the host"),
        )
        out = self.run_cli("send", "--dry-run").stdout.splitlines()
        self.assertEqual(
            out[2:4],
            ["PFTJobFailed on sentry: 1x, 1440 min, firing now", "PFTJobFailed on validator: 1x, 1440 min, firing now"],
        )
        self.assertIn("Stale acknowledgements (3; matched no alert in 24 h, remove them):", out)
        self.assertNotIn("Acknowledged", "\n".join(out))

    def test_ack_rejections_each_fail_open(self):
        good = ("PFTJobFailed", "validator", "2025-12-20T00:00Z", "ok")
        cases = {
            "3 fields": "PFTJobFailed\tvalidator\t2025-12-20T00:00Z",
            "5 fields": "PFTJobFailed\tvalidator\t2025-12-20T00:00Z\tr\textra",
            "spaces not tabs": "PFTJobFailed validator 2025-12-20T00:00Z reason",
            "bad alertname": ("PFTJob Failed", "sentry", "2025-12-20T00:00Z", "r"),
            "regex alertname": ("PFTJob.*", "sentry", "2025-12-20T00:00Z", "r"),
            "page-set alertname": ("PFTNodeNotFull", "validator", "2025-12-20T00:00Z", "r"),
            "heartbeat": ("PFTAlertPipelineWatchdog", "validator", "2025-12-20T00:00Z", "r"),
            "wildcard host": ("PFTJobFailed", "*", "2025-12-20T00:00Z", "r"),
            "glob host": ("PFTJobFailed", "valid*", "2025-12-20T00:00Z", "r"),
            "empty host": ("PFTJobFailed", "", "2025-12-20T00:00Z", "r"),
            "date only": ("PFTJobFailed", "sentry", "2025-12-20", "r"),
            "impossible date": ("PFTJobFailed", "sentry", "2025-02-30T00:00Z", "r"),
            "no Z suffix": ("PFTJobFailed", "sentry", "2025-12-20T00:00", "r"),
            "over 30 days": ("PFTJobFailed", "sentry", "2026-01-11T07:01Z", "r"),
            "empty reason": ("PFTJobFailed", "sentry", "2025-12-20T00:00Z", ""),
            "padded reason": ("PFTJobFailed", "sentry", "2025-12-20T00:00Z", " r"),
            "long reason": ("PFTJobFailed", "sentry", "2025-12-20T00:00Z", "r" * 121),
            "control char": ("PFTJobFailed", "sentry", "2025-12-20T00:00Z", "r\x1b[2J"),
            "CRLF line": "PFTJobFailed\tsentry\t2025-12-20T00:00Z\treason\r",
            "duplicate": good,
        }
        for what, bad in cases.items():
            with self.subTest(what):
                self.chronic()
                self.ack(good, bad)
                c = self.run_cli("ack", "check")
                self.assertEqual(c.returncode, 1, c.stdout)
                self.assertIn("line 3:", c.stdout)
                self.assertIn("INVALID (1 error(s))", c.stdout)
                out = self.run_cli("send", "--dry-run").stdout.splitlines()
                self.assertTrue(out[1].startswith("Acknowledgements IGNORED, ack file invalid (line 3: "), out[1])
                self.assertIn("PFTJobFailed on validator: 1x, 1440 min, firing now", out[3:5])
                self.assertNotIn("Acknowledged", "\n".join(out))

    def test_ack_file_level_rejections_fail_open(self):
        self.chronic()
        good = ("PFTJobFailed", "validator", "2025-12-20T00:00Z", "ok")
        self.ack(good, mode=0o666)
        self.assertIn("writable by group or other", self.run_cli("ack", "check").stdout)
        self.ack(good)
        link = os.path.join(self.tmp, "link.tsv")
        os.symlink(self.ackf, link)
        self.assertEqual(self.run_cli("ack", "check", ACK_FILE=link).returncode, 1)
        p = self.run_cli("ack", "check", PAGE_SET=os.path.join(self.tmp, "no-page-set"))
        self.assertEqual(p.returncode, 1)
        self.assertIn("needed to keep page alerts out of acks", p.stdout)
        with open(self.ackf, "wb") as fh:
            fh.write(b"PFTJobFailed\tvalidator\t2025-12-20T00:00Z\t\xff\n")
        self.assertIn("not UTF-8", self.run_cli("ack", "check").stdout)
        with open(self.ackf, "w") as fh:
            fh.write("#" * 70000 + "\n")
        self.assertIn("larger than 65536 bytes", self.run_cli("ack", "check").stdout)
        out = self.run_cli("send", "--dry-run").stdout.splitlines()
        self.assertTrue(out[1].startswith("Acknowledgements IGNORED"))
        self.assertIn("PFTJobFailed on validator: 1x, 1440 min, firing now", out)

    def test_invalid_ack_file_still_sends_everything_and_sets_metric(self):
        self.chronic()
        self.ack(
            ("PFTJobFailed", "validator", "2025-12-20T00:00Z", "ok"),
            ("PFTNodeNotFull", "validator", "2025-12-20T00:00Z", "r"),
        )
        p = self.run_cli("send")
        self.assertEqual(p.returncode, 0, p.stderr)
        body = self.sent()[0]["body"].splitlines()
        self.assertEqual(body[0].split(" (")[0], "Acknowledgements IGNORED, ack file invalid")
        self.assertIn("PFTNodeNotFull is in the page set", body[0])
        self.assertIn("PFTJobFailed on validator: 1x, 1440 min, firing now", body)
        self.assertIn("PFTNodeNotFull on validator: 1x, 40 min", body)
        tf = self.textfile()
        self.assertIn("pft_digest_ack_file_valid 0\n", tf)
        self.assertIn("pft_digest_ack_errors 1\n", tf)
        self.assertIn('pft_digest_ack_entries{state="active"} 0\n', tf)

    def test_ack_expiry_boundaries(self):
        self.chronic()
        # exactly now = expired (shown in full again); one minute later = active
        self.ack(
            ("PFTJobFailed", "validator", "2025-12-12T07:00Z", "r1"),
            ("PFTJobFailed", "sentry", "2025-12-12T07:01Z", "r2"),
        )
        out = self.run_cli("send", "--dry-run").stdout.splitlines()
        self.assertIn("PFTJobFailed on validator: 1x, 1440 min, firing now", out[1:5])
        self.assertNotIn("PFTJobFailed on sentry: 1x, 1440 min, firing now", out[1:5])
        self.assertIn("PFTJobFailed on validator: expired 2025-12-12T07:00Z (r1)", out)
        self.assertIn(
            "PFTJobFailed on sentry: 1x, 1440 min, firing now - ack until 2025-12-12T07:01Z (0.0 d, EXPIRES SOON): r2",
            out,
        )
        # the 30-day horizon: exactly 30 days ahead is accepted, one minute more is not
        self.ack(("PFTJobFailed", "validator", "2026-01-11T07:00Z", "r"))
        self.assertEqual(self.run_cli("ack", "check").returncode, 0)
        self.ack(("PFTJobFailed", "validator", "2026-01-11T07:01Z", "r"))
        self.assertEqual(self.run_cli("ack", "check").returncode, 1)
        self.assertEqual(self.run_cli("ack", "check", ACK_MAX_DAYS="31").returncode, 0)
        # EXPIRES SOON: within ACK_SOON_DAYS (3), not a minute beyond
        self.ack(
            ("PFTJobFailed", "validator", "2025-12-15T07:00Z", "a"),
            ("PFTJobFailed", "sentry", "2025-12-15T07:01Z", "b"),
        )
        out = "\n".join(self.run_cli("send", "--dry-run").stdout.splitlines())
        self.assertIn("until 2025-12-15T07:00Z (3.0 d, EXPIRES SOON): a", out)
        self.assertIn("until 2025-12-15T07:01Z (3.0 d): b", out)

    def test_page_alerts_are_never_acknowledged(self):
        self.chronic()
        # a page set that misses PFTNodeNotFull: the ack is accepted but still cannot hide the page="yes" row
        ps = os.path.join(self.tmp, "page-set.txt")
        with open(ps, "w") as fh:
            fh.write("# test\nPFTExporterDown\n")
        os.chmod(ps, 0o644)
        self.ack(("PFTNodeNotFull", "validator", "2025-12-20T00:00Z", "r"))
        out = self.run_cli("send", "--dry-run", PAGE_SET=ps).stdout.splitlines()
        self.assertEqual(
            out[5:7], ["Paged alerts, last 24 h (already pushed):", "PFTNodeNotFull on validator: 1x, 40 min"]
        )
        self.assertIn("Stale acknowledgements (1; matched no alert in 24 h, remove them):", out)
        self.assertNotIn("Acknowledged", "\n".join(out))
        # the real page set: every name in it is refused
        with open(PAGE_SET) as fh:
            names = [ln.strip() for ln in fh if ln.strip() and not ln.startswith("#")]
        self.assertGreater(len(names), 10)
        self.ack(*[(n, "validator", "2025-12-20T00:00Z", "r") for n in names])
        c = self.run_cli("ack", "check")
        self.assertEqual(c.returncode, 1)
        self.assertEqual(c.stdout.count("is in the page set"), len(names))

    def test_prometheus_down_keeps_expired_and_claims_no_stale(self):
        self.st["prom"] = {"minutes": (500, b"")}
        self.ack(
            ("PFTJobFailed", "validator", "2025-12-10T00:00Z", "old"),
            ("PFTJobFailed", "sentry", "2025-12-20T00:00Z", "new"),
        )
        p = self.run_cli("send", "--dry-run")
        self.assertEqual(p.returncode, 1)
        out = p.stdout.splitlines()
        self.assertTrue(out[1].startswith("Alert history: UNAVAILABLE"))
        self.assertIn("PFTJobFailed on validator: expired 2025-12-10T00:00Z (old)", out)
        self.assertNotIn("Stale", p.stdout)

    def test_max_bytes_cuts_ack_sections_first(self):
        rows = [(labels(f"PFTNew{i:02d}", "validator"), 500 + i) for i in range(20)]
        rows += [(labels(f"PFTOld{i:03d}", "validator"), 1440) for i in range(150)]
        self.st["prom"] = {"minutes": vec(*rows)}
        self.ack(*[(f"PFTOld{i:03d}", "validator", "2025-12-20T00:00Z", "chronic") for i in range(150)])
        p = self.run_cli("send", MAX_BYTES="1500")
        self.assertEqual(p.returncode, 0, p.stderr)
        body = self.sent()[0]["body"]
        self.assertLessEqual(len(body.encode()), 1500)
        lines = body.splitlines()
        self.assertEqual(len([ln for ln in lines if ln.startswith("PFTNew")]), 20)  # every new alert kept
        self.assertRegex(lines[-1], r"^\.\.\. \d+ more line\(s\) cut \(limit 1500 bytes\)$")
        kept_old = len([ln for ln in lines if ln.startswith("PFTOld")])
        self.assertEqual(kept_old + int(lines[-1].split()[1]), 150)
        self.assertLess(kept_old, 150)

    def test_ack_check_and_list_are_read_only(self):
        self.ack(
            ("PFTJobFailed", "validator", "2025-12-20T00:00Z", "a"),
            ("PFTJobFailed", "sentry", "2025-12-13T00:00Z", "b"),
            ("PFTDiskWillFillIn24h", "validator", "2025-12-01T00:00Z", "c"),
        )
        before = sorted(os.listdir(self.tmp))
        c = self.run_cli("ack", "check")
        self.assertEqual(
            (c.returncode, c.stdout.strip().splitlines()[-1]), (0, f"{self.ackf}: OK (3 entries: 2 active, 1 expired)")
        )
        li = self.run_cli("ack", "list")
        self.assertEqual(li.returncode, 0)
        self.assertEqual(
            [ln.split("\t")[0] for ln in li.stdout.splitlines()[:3]],
            ["expired  PFTDiskWillFillIn24h", "expiring PFTJobFailed", "active   PFTJobFailed"],
        )
        self.assertEqual(sorted(os.listdir(self.tmp)), before)
        self.assertEqual(os.listdir(self.textdir), [])
        self.assertEqual(self.st["queries"], [])
        os.unlink(self.ackf)
        self.assertEqual(self.run_cli("ack", "check").returncode, 0)
        self.assertEqual(self.run_cli("ack", "nope").returncode, 2)

    def test_metrics_subcommand_and_send_write_textfile(self):
        self.ack(
            ("PFTJobFailed", "validator", "2025-12-20T00:00Z", "a"),
            ("PFTJobFailed", "sentry", "2025-12-01T00:00Z", "b"),
        )
        p = self.run_cli("metrics", "--stdout")
        self.assertEqual(p.returncode, 0)
        self.assertIn("pft_digest_ack_file_valid 1\n", p.stdout)
        self.assertIn('pft_digest_ack_entries{state="active"} 1\n', p.stdout)
        self.assertIn('pft_digest_ack_entries{state="expired"} 1\n', p.stdout)
        self.assertIn(f"pft_digest_ack_last_check_timestamp_seconds {DAY1}\n", p.stdout)
        self.assertIsNone(self.textfile())
        self.assertEqual(self.run_cli("metrics").returncode, 0)
        self.assertEqual(self.textfile(), p.stdout)
        self.assertEqual(os.listdir(self.textdir), ["pft_digest_ack.prom"])  # no temp file left
        os.unlink(os.path.join(self.textdir, "pft_digest_ack.prom"))
        self.chronic()
        self.assertEqual(self.run_cli("send").returncode, 0)
        self.assertIn("pft_digest_ack_file_present 1\n", self.textfile())
        p = self.run_cli("send", "--force", TEXTFILE_DIR=os.path.join(self.tmp, "missing"))
        self.assertEqual(p.returncode, 1)  # sent, but the textfile could not be written
        self.assertEqual(len(self.sent()), 2)

    def test_bad_ack_settings(self):
        self.assertEqual(self.run_cli("send", "--dry-run", ACK_MAX_DAYS="x").returncode, 2)
        self.assertEqual(self.run_cli("send", "--dry-run", ACK_MAX_DAYS="0").returncode, 2)
        self.assertEqual(self.run_cli("ack", "check", ACK_SOON_DAYS="nan").returncode, 2)
        self.assertEqual(self.run_cli("metrics", "--bogus").returncode, 2)


if __name__ == "__main__":
    unittest.main()
