"""pft-metamon status against a stub Prometheus API (loopback, random port). Hand-written fixtures per case."""

import json
import os
import shutil
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

import pytest

CLI = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "pft-metamon.sh")

HEALTHY = {
    'up{job="pft-prometheus"}': "1",
    'up{job="pft-alertmanager"}': "1",
    'prometheus_config_last_reload_successful{job="pft-prometheus"}': "1",
    'alertmanager_config_last_reload_successful{job="pft-alertmanager"}': "1",
    'prometheus_notifications_alertmanagers_discovered{job="pft-prometheus"}': "1",
}


def group(n=10, bad=()):
    rules = [{"name": f"PFTMetamonR{i}", "health": "err" if f"PFTMetamonR{i}" in bad else "ok"} for i in range(n)]
    return {"name": "pft-metamon", "lastEvaluation": "2026-12-14T02:00:00Z", "rules": rules}


class Stub:
    def __init__(self, values=None, groups=None, alerts=()):
        self.values = dict(HEALTHY if values is None else values)
        self.groups = [group()] if groups is None else groups
        self.alerts = list(alerts)
        stub = self

        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                u = urlparse(self.path)
                if u.path == "/-/ready":
                    body = "ready"
                elif u.path == "/api/v1/query":
                    q = parse_qs(u.query)["query"][0]
                    res = [{"metric": {}, "value": [0, stub.values[q]]}] if q in stub.values else []
                    body = json.dumps({"status": "success", "data": {"resultType": "vector", "result": res}})
                elif u.path == "/api/v1/rules":
                    body = json.dumps({"status": "success", "data": {"groups": stub.groups}})
                elif u.path == "/api/v1/alerts":
                    body = json.dumps({"status": "success", "data": {"alerts": stub.alerts}})
                else:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.end_headers()
                self.wfile.write(body.encode())

            def log_message(self, *a):
                pass

        self.srv = HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.srv.server_port}"

    def close(self):
        self.srv.shutdown()


def run(url, *args, env=None):
    e = dict(os.environ, PROM=url, **(env or {}))
    return subprocess.run(["bash", CLI, *args], capture_output=True, text=True, env=e, timeout=60, check=False)


@pytest.fixture
def stub():
    made = []

    def make(**kw):
        s = Stub(**kw)
        made.append(s)
        return s

    yield make
    for s in made:
        s.close()


def test_ok(stub):
    p = run(stub().url, "status")
    assert p.returncode == 0, p.stdout + p.stderr
    assert "status: OK" in p.stdout
    assert "pft-prometheus=1 pft-alertmanager=1" in p.stdout
    assert "10 rules, unhealthy: 0" in p.stdout


def test_warn_when_metamon_alert_pending(stub):
    a = [
        {"labels": {"alertname": "PFTMetamonAlertmanagerNotifyFailing", "integration": "webhook"}, "state": "pending"},
        {"labels": {"alertname": "PFTDiskSpaceLow"}, "state": "firing"},
    ]
    p = run(stub(alerts=a).url, "status")
    assert p.returncode == 1
    assert "PFTMetamonAlertmanagerNotifyFailing[pending]" in p.stdout
    assert "PFTDiskSpaceLow" not in p.stdout  # only metamon alerts are reported


@pytest.mark.parametrize(
    ("key", "value", "reason"),
    [
        ('up{job="pft-alertmanager"}', "0", "self-scrape pft-alertmanager up=0"),
        ('up{job="pft-prometheus"}', None, "self-scrape pft-prometheus up=none"),
        ('prometheus_config_last_reload_successful{job="pft-prometheus"}', "0", "prometheus last reload successful=0"),
        (
            'alertmanager_config_last_reload_successful{job="pft-alertmanager"}',
            "0",
            "alertmanager last reload successful=0",
        ),
        ('prometheus_notifications_alertmanagers_discovered{job="pft-prometheus"}', "0", "alertmanagers discovered=0"),
    ],
)
def test_fail_per_input(stub, key, value, reason):
    v = dict(HEALTHY)
    if value is None:
        del v[key]
    else:
        v[key] = value
    p = run(stub(values=v).url, "status")
    assert p.returncode == 2
    assert f"reason: {reason}" in p.stdout


def test_fail_outranks_warn(stub):
    v = dict(HEALTHY, **{'up{job="pft-alertmanager"}': "0"})
    a = [{"labels": {"alertname": "PFTMetamonTargetDown"}, "state": "firing"}]
    p = run(stub(values=v, alerts=a).url, "status")
    assert p.returncode == 2 and "status: FAIL" in p.stdout


def test_fail_group_missing_or_wrong_size_or_unhealthy(stub):
    p = run(stub(groups=[]).url, "status")
    assert p.returncode == 2 and "has 0 rules (expected 10)" in p.stdout
    p = run(stub(groups=[group(9)]).url, "status")
    assert p.returncode == 2 and "has 9 rules (expected 10)" in p.stdout
    p = run(stub(groups=[group(bad=("PFTMetamonR3",))]).url, "status")
    assert p.returncode == 2 and "unhealthy metamon rules: PFTMetamonR3" in p.stdout


def test_fail_unreachable():
    p = run("http://127.0.0.1:9", "status")  # discard port: nothing listens
    assert p.returncode == 2
    assert "reason: prometheus unreachable at http://127.0.0.1:9" in p.stdout


def test_json(stub):
    a = [{"labels": {"alertname": "PFTMetamonTSDBFailures", "reason": "compaction"}, "state": "firing"}]
    p = run(stub(alerts=a).url, "status", "--json")
    assert p.returncode == 1
    d = json.loads(p.stdout)
    assert d["state"] == "WARN" and d["exit"] == 1
    assert d["up"] == {"pft-prometheus": "1", "pft-alertmanager": "1"}
    assert d["rule_group"]["n"] == 10
    assert d["alerts"] == [{"alert": "PFTMetamonTSDBFailures", "state": "firing", "labels": {"reason": "compaction"}}]
    assert d["reasons"] == ["PFTMetamonTSDBFailures firing"]


def test_usage_and_version(stub):
    url = stub().url
    assert run(url).returncode == 3
    assert run(url, "status", "--bogus").returncode == 3
    assert run(url, "status", "--json", "x").returncode == 3
    p = run(url, "version")
    assert p.returncode == 0 and p.stdout.startswith("pft-metamon ")


def test_missing_tool_is_exit_2(stub, tmp_path):
    for t in ("bash", "curl", "sed", "cat"):
        os.symlink(shutil.which(t), tmp_path / t)  # everything but jq
    p = run(stub().url, "status", env={"PATH": str(tmp_path)})
    assert p.returncode == 2 and "missing tool: jq" in p.stderr
