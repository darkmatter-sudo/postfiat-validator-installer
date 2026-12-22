#!/usr/bin/env python3
"""Tests for pft-dockerdisk (pft_dockerdisk.py + pft-dockerdisk.sh).

fixtures/validator and fixtures/sentry are real captures of both hosts (tests/capture-fixture.sh, 2026-12-08),
reduced to the fields the collector reads. Expected values below were derived from those files with jq (the command
is in each comment), not from the code under test. FakeDocker serves the fixtures over a real unix socket so the
socket path, the GET allowlist and the timeouts run as in production; it records every request line it receives.
Run: TMPDIR=$HOME/.cache python3 -m pytest -q -p no:cacheprovider dockerdisk/tests
"""

import http.server
import json
import os
import shutil
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
sys.path.insert(0, PKG)
import pft_dockerdisk as dd

HELPER = os.path.join(PKG, "pft_dockerdisk.py")
SH = os.path.join(PKG, "pft-dockerdisk.sh")
FIX = os.path.join(HERE, "fixtures")
GIB = 1073741824
NOW = 1796760000


def fixture(host, name):
    with open(os.path.join(FIX, host, name), encoding="utf-8") as fh:
        return fh.read() if name == "statvfs" else json.load(fh)


class FakeDocker:
    """Docker Engine API stand-in on a unix socket. mode: ok | 500 | junk | hang | missing-node."""

    def __init__(self, sock, host, root, mode="ok"):
        self.requests = []
        fake = self
        self.mode = mode
        self.bodies = {
            "/system/df": fixture(host, "df.json"),
            "/info": {"DockerRootDir": root},
            "/containers/" + fixture(host, "inspect.json")["Name"].lstrip("/") + "/json": fixture(host, "inspect.json"),
        }

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_any(self):
                fake.requests.append(f"{self.command} {self.path}")
                if fake.mode == "hang":
                    time.sleep(3)
                    return
                if fake.mode == "500":
                    self.send_response(500)
                    self.end_headers()
                    return
                body = fake.bodies.get(self.path)
                if body is None or (fake.mode == "missing-node" and self.path.startswith("/containers/")):
                    self.send_response(404)
                    self.end_headers()
                    self.wfile.write(b'{"message":"No such container"}')
                    return
                data = b"not json{" if fake.mode == "junk" else json.dumps(body).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = do_DELETE = do_any

        class S(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            daemon_threads = True

            def get_request(self):
                req, _ = self.socket.accept()
                return req, ("local", 0)

        self.srv = S(sock, H)
        self.t = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.t.start()

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()


class Env(unittest.TestCase):
    host = "validator"
    container = "postfiatd"

    def setUp(self):
        self.d = tempfile.mkdtemp(prefix="dd-")
        self.sock = os.path.join(self.d, "docker.sock")
        self.tf = os.path.join(self.d, "textfile")
        os.mkdir(self.tf)
        self.conf = os.path.join(self.d, "dd.env")
        self.fake = None
        self.write_conf()
        self.env = dict(os.environ, PFT_DD_TEST="1", PFT_DD_CONF=self.conf, PFT_DD_HELPER=HELPER)

    def tearDown(self):
        if self.fake:
            self.fake.close()
        shutil.rmtree(self.d)

    def write_conf(self, **kw):
        c = {
            "HOST": self.host,
            "CONTAINER": self.container,
            "DOCKER_SOCK": self.sock,
            "DOCKER_TIMEOUT": "5",
            "TEXTFILE_DIR": self.tf,
        }
        c.update(kw)
        with open(self.conf, "w", encoding="utf-8") as fh:
            fh.write("".join(f"{k}={v}\n" for k, v in c.items()))

    def serve(self, mode="ok"):
        self.fake = FakeDocker(self.sock, self.host, self.d, mode)
        return self.fake

    def run_helper(self, *args, env=None):
        return subprocess.run(
            [sys.executable, "-I", HELPER, "--conf", self.conf, *args],
            capture_output=True,
            text=True,
            env=env or self.env,
            timeout=60,
            stdin=subprocess.DEVNULL,
        )

    def run_sh(self, *args, env=None):
        return subprocess.run(
            ["bash", SH, *args],
            capture_output=True,
            text=True,
            env=env or self.env,
            timeout=60,
            stdin=subprocess.DEVNULL,
        )

    def prom(self):
        with open(os.path.join(self.tf, f"pft_dockerdisk_{self.host}.prom"), encoding="utf-8") as fh:
            return fh.read()

    def offline(self, host):
        files = [
            f"--df-file={os.path.join(FIX, host, 'df.json')}",
            f"--info-file={os.path.join(FIX, host, 'info.json')}",
        ]
        files.append(f"--inspect-file={os.path.join(FIX, host, 'inspect.json')}")
        files.append("--statvfs=" + fixture(host, "statvfs").strip())
        return [*files, f"--now={NOW}"]


def sample(text, name, **labels):
    """value of the one sample of pft_dockerdisk_NAME whose labels include LABELS (error if not exactly one)."""
    hits = []
    for line in text.splitlines():
        if not line.startswith(f"pft_dockerdisk_{name}{{"):
            continue
        lab, val = line[len(f"pft_dockerdisk_{name}{{") :].rsplit("} ", 1)
        got = dict(kv.split("=", 1) for kv in lab.split(","))
        if all(got.get(k) == f'"{v}"' for k, v in labels.items()):
            hits.append(float(val))
    assert len(hits) == 1, f"{name} {labels}: {len(hits)} samples"
    return hits[0]


class TestFixtures(unittest.TestCase):
    """analyse() on the real captures; expected numbers from jq over the same files."""

    def rep(self, host, container):
        conf = dict(dd.DEFAULTS, HOST=host, CONTAINER=container)
        fs = tuple(int(x) for x in fixture(host, "statvfs").strip().split(":"))
        return dd.analyse(conf, fixture(host, "df.json"), fixture(host, "inspect.json"), fs)

    def test_validator_capture(self):
        r = self.rep("validator", "postfiatd")
        # jq '[.Images[]|select(.Containers>0)]|length' df.json -> 4; total 16; no untagged image
        self.assertEqual(
            (r["images"]["used"]["n"], r["images"]["unused"]["n"], r["images"]["dangling"]["n"]), (4, 12, 0)
        )
        # jq '[.Images[]|select(.Containers==0)|.Size-.SharedSize]|add' -> 3254528483
        self.assertEqual(r["reclaimable"]["images"], 3254528483)
        # jq '[.Volumes[]|select(.UsageData.RefCount==0)]|length, (map(.UsageData.Size)|add)' -> 149, 99239976
        self.assertEqual((r["volumes"]["dangling"]["n"], r["volumes"]["dangling"]["bytes"]), (149, 99239976))
        self.assertEqual(r["volumes"]["in_use"]["n"], 4)
        self.assertEqual(r["reclaimable"]["volumes"], 99239976)
        self.assertEqual(r["containers"]["stopped"]["n"], 0)
        self.assertEqual(r["reclaimable"]["total"], 3254528483 + 99239976)
        # node: data and config are volumes, the log dir is a bind mount (no size)
        m = r["node"]["mounts"]
        self.assertEqual(m["data"], {"is_volume": True, "bytes": 21541158})
        self.assertEqual(m["log"], {"is_volume": False, "bytes": None})

    def test_sentry_capture(self):
        r = self.rep("sentry", "postfiatd-sentry")
        # three stopped rollback copies keep the node's three volumes referenced (RefCount 4): nothing dangling
        self.assertEqual((r["containers"]["running"]["n"], r["containers"]["stopped"]["n"]), (1, 3))
        # jq '[.Containers[]|select(.State!="running")|.SizeRw]|add' -> 417792
        self.assertEqual(r["reclaimable"]["containers"], 417792)
        self.assertEqual((r["volumes"]["in_use"]["n"], r["volumes"]["dangling"]["n"]), (3, 0))
        self.assertEqual(r["images"]["used"]["n"], 1)
        self.assertEqual(r["reclaimable"]["total"], 417792)
        m = r["node"]["mounts"]
        self.assertEqual(m["log"], {"is_volume": True, "bytes": 203444242})
        self.assertEqual(m["data"]["bytes"], 21125882)

    def test_states_partition_totals(self):
        for host, c in (("validator", "postfiatd"), ("sentry", "postfiatd-sentry")):
            df = fixture(host, "df.json")
            r = self.rep(host, c)
            self.assertEqual(sum(v["n"] for v in r["images"].values()), len(df["Images"]))
            self.assertEqual(sum(v["n"] for v in r["containers"].values()), len(df["Containers"]))
            self.assertEqual(sum(v["n"] for v in r["volumes"].values()), len(df["Volumes"]))

    def test_synthetic_edge_cases(self):
        """hand-built: dangling image, shared bigger than size, size -1 volume, build cache idle/shared/in use."""
        df = {
            "LayersSize": 100,
            "Images": [
                {"Id": "a", "RepoTags": ["x:1"], "Size": 50, "SharedSize": 10, "Containers": 0},  # unused, unique 40
                {"Id": "b", "RepoTags": [], "Size": 30, "SharedSize": -1, "Containers": 0},  # dangling, unique 30
                {"Id": "c", "RepoTags": ["<none>:<none>"], "Size": 5, "SharedSize": 9, "Containers": 0},  # dangling, 0
                {"Id": "d", "RepoTags": ["y:1"], "Size": 70, "SharedSize": 0, "Containers": -1},  # used via ImageID
            ],
            "Containers": [
                {"Id": "1", "State": "exited", "SizeRw": 7, "ImageID": "d"},
                {"Id": "2", "State": "paused", "SizeRw": 3, "ImageID": "d"},
            ],
            "Volumes": [
                {"Name": "v1", "UsageData": {"RefCount": 0, "Size": -1}},
                {"Name": "v2", "UsageData": {"RefCount": 0, "Size": 11}},
                {"Name": "v3", "UsageData": {"RefCount": 2, "Size": 13}},
            ],
            "BuildCache": [
                {"ID": "b1", "Size": 17, "InUse": False, "Shared": False},
                {"ID": "b2", "Size": 19, "InUse": False, "Shared": True},
                {"ID": "b3", "Size": 23, "InUse": True, "Shared": False},
            ],
        }
        conf = dict(dd.DEFAULTS, HOST="validator")
        r = dd.analyse(conf, df, None, (1000, 500))
        self.assertEqual({s: v["n"] for s, v in r["images"].items()}, {"used": 1, "unused": 1, "dangling": 2})
        self.assertEqual(r["reclaimable"]["images"], 40 + 30 + 0)
        self.assertEqual(r["reclaimable"]["containers"], 7)  # paused counts as running
        self.assertEqual((r["volume_size_unknown"], r["reclaimable"]["volumes"]), (1, 11))
        self.assertEqual(r["reclaimable"]["build_cache"], 17)
        self.assertEqual(r["reclaimable"]["total"], 70 + 7 + 11 + 17)
        self.assertFalse(r["node"]["present"])
        text = dd.metrics(r, 0.5, NOW)
        self.assertEqual(sample(text, "node_present", container="postfiatd"), 0)
        self.assertNotIn("pft_dockerdisk_node_volume_bytes{", text)

    def test_api_152_nested_items(self):
        """API 1.52 also nests the lists under <Kind>Usage.Items; a df without top-level lists still works."""
        df = fixture("sentry", "df.json")
        nested = {"LayersSize": df["LayersSize"], "BuildCache": df["BuildCache"]}
        for k in ("Images", "Containers", "Volumes"):
            nested[k[:-1] + "Usage"] = {"Items": df[k]}
        conf = dict(dd.DEFAULTS, HOST="sentry", CONTAINER="postfiatd-sentry")
        a = dd.analyse(conf, df, None, (1, 1))
        b = dd.analyse(conf, nested, None, (1, 1))
        self.assertEqual(a, b)


class TestMetricsFile(Env):
    def test_offline_metrics_both_hosts(self):
        for host, c in (("validator", "postfiatd"), ("sentry", "postfiatd-sentry")):
            self.host = host
            self.write_conf(CONTAINER=c)
            p = self.run_helper(*self.offline(host), "metrics")
            self.assertEqual(p.returncode, 0, p.stderr)
            text = p.stdout
            self.assertLess(len(text.encode()), 65536)
            for line in text.splitlines():
                if line.startswith("#"):
                    self.assertRegex(line, r"^# (HELP|TYPE) pft_dockerdisk_[a-z_]+ ")
                else:
                    self.assertRegex(line, r'^pft_dockerdisk_[a-z_]+\{host="' + host + r'"[^{}]*\} -?[0-9.e+]+$')
            self.assertEqual(sample(text, "up"), 1)
            self.assertEqual(sample(text, "report_timestamp_seconds"), NOW)
            self.assertEqual(sample(text, "node_present", container=c), 1)
            self.assertEqual(sample(text, "node_mount_is_volume", container=c, role="data"), 1)
        # sentry values from the capture (see TestFixtures)
        self.assertEqual(sample(text, "reclaimable_bytes", kind="total"), 417792)
        self.assertEqual(sample(text, "containers", state="stopped"), 3)

    def test_collect_through_socket_writes_atomically(self):
        fake = self.serve()
        old = os.path.join(self.tf, "pft_dockerdisk_validator.prom")
        with open(old, "w", encoding="utf-8") as fh:
            fh.write("old\n")
        p = self.run_sh("collect")
        self.assertEqual(p.returncode, 0, p.stderr)
        text = self.prom()
        self.assertEqual(sample(text, "up"), 1)
        self.assertEqual(sample(text, "volumes", state="dangling"), 149)
        self.assertEqual(sample(text, "reclaimable_bytes", kind="total"), 3254528483 + 99239976)
        sv = os.statvfs(self.d)
        self.assertEqual(sample(text, "fs_size_bytes"), sv.f_blocks * sv.f_frsize)
        self.assertEqual(os.listdir(self.tf), ["pft_dockerdisk_validator.prom"])  # no temp file left behind
        self.assertEqual(stat.S_IMODE(os.stat(old).st_mode), 0o644)
        # read-only: exactly the three allowlisted GETs, nothing else
        self.assertEqual(sorted(fake.requests), ["GET /containers/postfiatd/json", "GET /info", "GET /system/df"])

    def test_report_human_and_json(self):
        self.serve()
        p = self.run_sh("report")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("volumes dangling   149  size 0.09 GiB", p.stdout)
        self.assertIn("node postfiatd log: bind -", p.stdout)
        p = self.run_sh("report", "--json")
        self.assertEqual(json.loads(p.stdout)["reclaimable"]["volumes"], 99239976)


class TestNegativeControls(Env):
    """Each control must fail for its own exact reason (asserted on stderr / the file), never silently."""

    def down(self, p, reason):
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn(reason, p.stderr)
        self.assertEqual(self.prom(), dd.down_text("validator"))

    def test_nc1_request_outside_allowlist_is_refused_before_sending(self):
        fake = self.serve()
        conf = dict(dd.DEFAULTS, DOCKER_SOCK=self.sock, DOCKER_TIMEOUT="5")
        for path in (
            "/containers/prune",
            "/volumes/prune",
            "/images/json",
            "/containers/postfiatd/exec",
            "/system/df?x",
        ):
            with self.assertRaisesRegex(dd.DockerError, "refused request outside the read-only allowlist"):
                dd.api_get(conf, path)
        self.assertEqual(fake.requests, [])

    def test_nc2_socket_missing(self):
        self.down(self.run_sh("collect"), "GET /system/df: FileNotFoundError")

    def test_nc3_timeout(self):
        self.write_conf(DOCKER_TIMEOUT="1")
        self.serve("hang")
        t0 = time.monotonic()
        p = self.run_sh("collect")
        self.assertLess(time.monotonic() - t0, 10)
        self.down(p, "GET /system/df: TimeoutError")

    def test_nc4_http_error(self):
        self.serve("500")
        self.down(self.run_sh("collect"), "GET /system/df: HTTP 500")

    def test_nc5_not_json(self):
        self.serve("junk")
        self.down(self.run_sh("collect"), "GET /system/df: not JSON")

    def test_nc6_text_over_cap(self):
        self.write_conf(TEXT_MAX_BYTES="1000")
        self.serve()
        self.down(self.run_sh("collect"), "is over TEXT_MAX_BYTES 1000: up 0")

    def test_nc7_conf_not_root_owned(self):
        env = dict(self.env)
        del env["PFT_DD_TEST"]
        p = self.run_helper("metrics", env=env)
        self.assertEqual(p.returncode, 3)
        self.assertIn("is not root-owned", p.stderr)

    def test_nc8_conf_values_refused(self):
        for kw, reason in (
            ({"BOGUS": "1"}, "unknown key BOGUS"),
            ({"TEXT_MAX_BYTES": "70000"}, "bad TEXT_MAX_BYTES '70000'"),
            ({"DOCKER_SOCK": "docker.sock"}, "bad DOCKER_SOCK"),
            ({"CONTAINER": "a b"}, "bad CONTAINER"),
            ({"HOST": "Bad_Host"}, "bad HOST"),
        ):
            self.write_conf(**kw)
            p = self.run_helper("metrics")
            self.assertEqual(p.returncode, 3, kw)
            self.assertIn(reason, p.stderr)

    def test_nc9_node_container_missing_is_reported_not_failed(self):
        self.serve("missing-node")
        p = self.run_sh("collect")
        self.assertEqual(p.returncode, 0, p.stderr)
        text = self.prom()
        self.assertEqual(sample(text, "up"), 1)
        self.assertEqual(sample(text, "node_present", container="postfiatd"), 0)
        self.assertNotIn("node_volume_bytes{", text)

    def test_nc10_metrics_fails_without_writing(self):
        p = self.run_helper("metrics")  # no socket
        self.assertEqual(p.returncode, 4)
        self.assertIn("GET /system/df: FileNotFoundError", p.stderr)
        self.assertEqual(os.listdir(self.tf), [])


class TestPullValidate(Env):
    def good(self, host):
        p = subprocess.run(
            [sys.executable, "-I", HELPER, "--conf", self.conf, *self.offline(host), "metrics"],
            capture_output=True,
            text=True,
            env=dict(self.env, PFT_DD_TEST="1"),
            check=True,
        )
        return p.stdout.replace('host="validator"', f'host="{host}"')

    def write(self, name, text):
        p = os.path.join(self.d, name)
        with open(p, "w", encoding="utf-8") as fh:
            fh.write(text)
        return p

    def test_validate_accepts_and_refuses(self):
        self.host = "sentry"
        self.write_conf(CONTAINER="postfiatd-sentry")
        ok = self.write("ok.prom", self.good("sentry"))
        self.assertEqual(self.run_sh("validate", ok, "sentry").returncode, 0)
        for text, reason in (
            (self.good("sentry").replace('host="sentry"', 'host="validator"'), 'first label is not host="sentry"'),
            ("\n".join(x for x in self.good("sentry").splitlines() if "_up{" not in x) + "\n", "no pft_dockerdisk_up"),
            ('pft_other{host="sentry"} 1\n', "not a pft_dockerdisk_ sample"),
            ('pft_dockerdisk_up{host="sentry"} 1 x\n', "malformed sample"),
        ):
            p = self.run_sh("validate", self.write("bad.prom", text), "sentry")
            self.assertEqual(p.returncode, 2)
            self.assertIn(reason, p.stdout)

    def test_pull_copies_a_valid_file_and_refuses_a_bad_one(self):
        remote = os.path.join(self.d, "remote")
        os.mkdir(remote)
        # one rendering: good() runs the collector, whose query_duration_seconds is measured wall time, so a second
        # call can differ by 0.001 s on a busy host (seen 2026-12-22) and the copy would look wrong when it is not
        good = self.good("sentry")
        self.write(os.path.join("remote", "pft_dockerdisk_sentry.prom"), good)
        env = dict(self.env, PFT_DD_PULL_SSH="env", PFT_DD_REMOTE_DIR=remote, PFT_DD_TEXTFILE_DIR=self.tf)
        p = self.run_sh("pull", "--host", "sentry", env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        with open(os.path.join(self.tf, "pft_dockerdisk_sentry.prom"), encoding="utf-8") as fh:
            self.assertEqual(fh.read(), good)
        self.write(os.path.join("remote", "pft_dockerdisk_sentry.prom"), 'pft_dockerdisk_up{host="validator"} 1\n')
        p = self.run_sh("pull", "--host", "sentry", env=env)
        self.assertEqual(p.returncode, 2)
        self.assertIn("validation failed", p.stderr)
        self.assertEqual(sorted(os.listdir(self.tf)), ["pft_dockerdisk_sentry.prom"])  # old copy kept, no temp


if __name__ == "__main__":
    unittest.main()
