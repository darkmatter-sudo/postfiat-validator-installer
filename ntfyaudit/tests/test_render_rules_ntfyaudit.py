"""render_rules_ntfyaudit: Go-template subset, unknown actions fail, and a fake-Prometheus end-to-end run."""

import json
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import render_rules_ntfyaudit as rr

L = {"host": "sentry", "job": "x", "severity": "critical", "state": "local_stale", "empty": ""}


@pytest.mark.parametrize(
    ("tpl", "want"),
    [
        ("plain text", "plain text"),
        ("{{ $labels.host }} down", "sentry down"),
        ("{{ $labels.missing }}", "<no value>"),
        ("v={{ $value }}", "v=1.5"),
        ('{{ printf "%.2f" $value }}', "1.50"),
        ('{{ $value | printf "%.0f" }}', "2"),
        ('{{ printf "%d of %s" $value $labels.job }}', "1 of x"),
        ('{{ printf "%q" $labels.job }}', '"x"'),
        ('100%% {{ printf "%%" }}', "100%% %"),
        ('{{ or $labels.empty "fallback" }}', "fallback"),
        ('{{ or $labels.host "fallback" }}', "sentry"),
        ('{{ if eq $labels.state "ok" }}A{{ else if eq $labels.state "local_stale" }}B{{ else }}C{{ end }}', "B"),
        ('{{ if eq $labels.state "ok" }}A{{ else }}C{{ end }}', "C"),
        ("{{ if $labels.empty }}A{{ end }}.", "."),
        ("{{ with $labels.job }}job={{ . }}{{ else }}none{{ end }}", "job=x"),
        ("{{ with $labels.empty }}job={{ . }}{{ else }}none{{ end }}", "none"),
        ("{{- $labels.host -}}", "sentry"),
    ],
    ids=[f"tpl{i:02d}" for i in range(17)],
)
def test_render_subset(tpl, want):
    assert rr.render(tpl, L) == want


@pytest.mark.parametrize(
    ("fn", "value", "want"),
    [
        ("humanize", 1234567, "1.235M"),
        ("humanize", 0.0015, "1.5m"),
        ("humanize", 0, "0"),
        ("humanize1024", 3 * 2**30, "3Gi"),
        ("humanize1024", 512, "512"),
        ("humanizeDuration", 3725, "1h 2m 5s"),
        ("humanizeDuration", 90061, "1d 1h 1m 1s"),
        ("humanizeDuration", 0.25, "250ms"),
        ("humanizePercentage", 0.973, "97.3%"),
    ],
    ids=[f"h{i}" for i in range(9)],
)
def test_humanize_family(fn, value, want):
    assert rr.render("{{ $value | " + fn + " }}", L, value) == want


@pytest.mark.parametrize(
    "tpl",
    [
        "{{ range $labels }}x{{ end }}",
        "{{ $labels.host | toUpper }}",
        '{{ template "x" }}',
        '{{ if eq $labels.host "a" }}x',
        "{{ end }}",
        "{{ with $labels.host }}a{{ else if $labels.job }}b{{ end }}",
        '{{ printf "%x" $value }}',
        '{{ printf "%s %s" $labels.host }}',
        "{{ $externalURL }}",
    ],
    ids=[
        "range",
        "unknown_filter",
        "template",
        "if_no_end",
        "stray_end",
        "with_else_if",
        "printf_verb_x",
        "printf_missing_arg",
        "unknown_var",
    ],
)
def test_unsupported_raises(tpl):
    with pytest.raises(rr.RenderError):
        rr.render(tpl, L)


def test_template_labels_and_expr_metrics():
    assert rr.template_labels("{{ $labels.b }} {{ $labels.a }} {{ $labels.b }}") == ["a", "b"]
    known = {"up", "pft_x", "host"}
    assert rr.expr_metrics('up{job="pft_x"} == 0 and on(host) pft_x', known) == ["host", "pft_x", "up"]


# --- fake Prometheus end to end ----------------------------------------------------------------------------
RULE_FILE = "/etc/prometheus/rules/demo.rules.yml"
RULES = {
    "groups": [
        {
            "file": RULE_FILE,
            "rules": [
                {
                    "name": "DemoDown",
                    "query": "pft_demo_up == 0",
                    "labels": {"severity": "critical"},
                    "annotations": {"summary": "demo on {{ $labels.host }} ({{ $labels.path }}) down"},
                },
                {
                    "name": "DemoStatic",
                    "query": "vector(1)",
                    "labels": {"severity": "warning"},
                    "annotations": {"summary": "static text"},
                },
            ],
        }
    ]
}
SERIES = [
    {"metric": {"host": "validator", "path": "/var/lib/demo"}},
    {"metric": {"host": "sentry", "path": "/home/alice/demo"}},  # pubscan:allow=home-path (synthetic fixture)
]
ACTIVE = [
    {
        "labels": {"alertname": "DemoDown", "host": "sentry", "severity": "critical"},
        "annotations": {"summary": "rendered by prometheus"},
    }
]


CALLS = []


class FakeProm(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        CALLS.append((u.path, q.get("query", [""])[0]))
        if u.path == "/api/v1/label/__name__/values":
            data = ["pft_demo_up", "up"]
        elif u.path == "/api/v1/rules":
            data = RULES
        elif u.path == "/api/v1/alerts":
            data = {"alerts": ACTIVE}
        elif u.path == "/api/v1/query":
            qq = q["query"][0]
            data = {"result": SERIES if "__name__" in qq else []}
        else:
            self.send_response(404)
            self.end_headers()
            return
        body = json.dumps({"status": "success", "data": data}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)


@pytest.fixture
def prom():
    CALLS.clear()
    srv = ThreadingHTTPServer(("127.0.0.1", 0), FakeProm)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    yield f"http://127.0.0.1:{srv.server_address[1]}"
    srv.shutdown()


@pytest.fixture
def repo(tmp_path):
    d = tmp_path / "repo" / "alerts"
    d.mkdir(parents=True)
    (d / "demo.rules.yml").write_text("groups:\n- name: demo\n  rules:\n  - alert: DemoDown\n  - alert: DemoStatic\n")
    return tmp_path / "repo"


def test_end_to_end(prom, repo, tmp_path, capsys):
    out = tmp_path / "out.jsonl"
    assert rr.main(["--prom", prom, "--repo", str(repo), str(out)]) == 0
    recs = [json.loads(x) for x in out.read_text().splitlines()]
    msgs = sorted((r["origin"], r["host"], r["fields"]["message"]) for r in recs)
    assert msgs == [
        ("active", "sentry", "rendered by prometheus"),
        ("series", "sentry", "demo on sentry (/home/alice/demo) down"),  # pubscan:allow=home-path (synthetic fixture)
        ("series", "validator", "demo on validator (/var/lib/demo) down"),
        ("static", "validator", "static text"),
    ]
    down = [r for r in recs if r["fields"]["title"] == "[FIRING] DemoDown"]
    assert {r["source"] for r in down} == {"alerts/demo.rules.yml:4"}
    assert {r["fields"]["priority"] for r in down} == {"high"}
    static = next(r for r in recs if r["origin"] == "static")
    assert static["source"] == "alerts/demo.rules.yml:5" and static["fields"]["priority"] == "default"
    assert "RESULT: rules=2 payloads=4 origin_active=1 origin_series=2 origin_static=1" in capsys.readouterr().out
    # the series query groups by the template labels plus host
    assert any(q.startswith("count by (host, path) ({__name__=~") for _, q in CALLS)


def test_unknown_action_in_live_rule_exits_2(prom, repo, tmp_path, monkeypatch, capsys):
    bad = json.loads(json.dumps(RULES))
    bad["groups"][0]["rules"][1]["annotations"]["summary"] = "{{ range $labels }}x{{ end }}"
    monkeypatch.setattr(sys.modules[__name__], "RULES", bad)
    out = tmp_path / "out.jsonl"
    assert rr.main(["--prom", prom, "--repo", str(repo), str(out)]) == 2
    assert not out.exists()
    assert "RenderError" in capsys.readouterr().err


def test_rule_not_in_repo_exits_2(prom, tmp_path, capsys):
    (tmp_path / "empty" / "alerts").mkdir(parents=True)
    out = tmp_path / "out.jsonl"
    assert rr.main(["--prom", prom, "--repo", str(tmp_path / "empty"), str(out)]) == 2
    assert not out.exists()
    assert "not found" in capsys.readouterr().err


def test_dead_prometheus_exits_2(tmp_path, capsys):
    out = tmp_path / "out.jsonl"
    assert rr.main(["--prom", "http://127.0.0.1:9", str(out)]) == 2
    assert not out.exists()
    assert "render_rules_ntfyaudit:" in capsys.readouterr().err


@pytest.mark.parametrize("argv", [[], ["--max-combos", "x", "o"], ["--bogus", "o"]], ids=["no_out", "bad_max", "bogus"])
def test_usage_exits_2(argv):
    assert rr.main(argv) == 2
