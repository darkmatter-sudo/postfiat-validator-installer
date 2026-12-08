"""Offline tests for pft_rpcauthz.py: recorded responses replayed by local fake servers, cfg parsing, policy evaluation,
and the read-only guarantee (mutating methods are refused before any socket is opened)."""

import base64
import hashlib
import http.client
import json
import socket
import struct
import subprocess
import sys
import threading
from pathlib import Path

import pytest
import yaml

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT))
import pft_rpcauthz as rz

FX = json.loads((HERE / "fixtures" / "responses.json").read_text())
POLICY = yaml.safe_load((ROOT / "policy" / "expected.yaml").read_text())
MUTATING = [
    "stop",
    "connect",
    "ledger_accept",
    "log_rotate",
    "validation_create",
    "submit",
    "sign",
    "peer_reservations_add",
    "feature",
    "unl_list",
    "can_delete",
]


# ---------- fake servers replaying recorded answers ----------
def _serve(handler):
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(8)
    seen = []

    def loop():
        while True:
            try:
                c, _ = srv.accept()
            except OSError:
                return
            with c:
                handler(c, seen)

    threading.Thread(target=loop, daemon=True).start()
    return srv, srv.getsockname()[1], seen


def _read_http(c):
    data = b""
    while b"\r\n\r\n" not in data:
        data += c.recv(4096)
    head, body = data.split(b"\r\n\r\n", 1)
    ln = [int(x.split(b":")[1]) for x in head.split(b"\r\n") if x.lower().startswith(b"content-length")]
    while ln and len(body) < ln[0]:
        body += c.recv(4096)
    return head, body


def http_replay(key):
    fx = FX[key]

    def h(c, seen):
        _, body = _read_http(c)
        seen.append(json.loads(body))
        b = fx["body"].encode()
        reason = {200: "OK", 403: "Forbidden", 500: "Internal Server Error"}[fx["status"]]
        c.sendall(
            f"HTTP/1.1 {fx['status']} {reason}\r\nContent-Length: {len(b)}\r\nConnection: close\r\n\r\n".encode() + b
        )

    return _serve(h)


def ws_replay(key):
    fx = FX[key]

    def h(c, seen):
        head, _ = _read_http(c)
        k = next(x.split(b":", 1)[1].strip() for x in head.split(b"\r\n") if x.lower().startswith(b"sec-websocket-key"))
        acc = base64.b64encode(hashlib.sha1(k + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
        c.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n")
        c.sendall(b"Sec-WebSocket-Accept: " + acc + b"\r\n\r\n")
        _b0, b1 = c.recv(2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack("!H", c.recv(2))[0]
        mask = c.recv(4)
        payload = b""
        while len(payload) < n:
            payload += c.recv(n - len(payload))
        seen.append(json.loads(bytes(x ^ mask[i % 4] for i, x in enumerate(payload))))
        out = fx["body"].encode()
        hdr = struct.pack("!BB", 0x81, len(out)) if len(out) < 126 else struct.pack("!BBH", 0x81, 126, len(out))
        c.sendall(hdr + out)

    return _serve(h)


# ---------- classification of recorded answers ----------
@pytest.mark.parametrize(
    "key,want",
    [
        ("http_server_info", "allowed"),
        ("http_peers_forbidden", "denied"),
        ("wss_server_info", "allowed"),
        ("wss_peers_forbidden", "denied"),
        ("synthetic_http_no_permission", "denied"),
        ("synthetic_http_peers_allowed", "allowed"),
        ("synthetic_http_500", "error"),
        ("synthetic_http_validator_info_not_validator", "allowed"),  # authorized; handler refused (not a validator)
        ("synthetic_http_unknown_cmd", "error"),
    ],
)
def test_classify_recorded(key, want):
    assert rz.classify_body(FX[key]["status"], FX[key]["body"].encode())[0] == want


@pytest.mark.parametrize(
    "key,method,want",
    [
        ("http_server_info", "server_info", "allowed"),
        ("http_peers_forbidden", "peers", "denied"),
        ("synthetic_http_peers_allowed", "peers", "allowed"),
        ("synthetic_http_500", "consensus_info", "error"),
    ],
)
def test_http_probe_against_replay(key, method, want):
    srv, port, seen = http_replay(key)
    try:
        r = rz.probe("node_net", "127.0.0.1", port, "http", method)
    finally:
        srv.close()
    assert r["outcome"] == want
    assert seen == [{"method": method, "params": [{}]}]  # exactly the read-only request, no arguments


@pytest.mark.parametrize(
    "key,method,want", [("wss_server_info", "server_info", "allowed"), ("wss_peers_forbidden", "peers", "denied")]
)
def test_ws_probe_against_replay(key, method, want):
    srv, port, seen = ws_replay(key)
    try:
        r = rz.probe("node_net", "127.0.0.1", port, "ws", method)
    finally:
        srv.close()
    assert r["outcome"] == want
    assert seen == [{"id": 1, "command": method}]


def test_closed_port_is_unreachable():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    for scheme in ("http", "ws", "wss"):
        assert rz.probe("host_loopback", "127.0.0.1", port, scheme, "server_info")["outcome"] == "unreachable"


def test_accept_then_close_is_unreachable():  # what docker-proxy does when nothing listens in the container
    srv, port, _ = _serve(lambda c, seen: None)
    try:
        for scheme in ("http", "ws"):
            assert rz.probe("host_loopback", "127.0.0.1", port, scheme, "peers")["outcome"] == "unreachable"
    finally:
        srv.close()


# ---------- read-only guarantee ----------
@pytest.fixture
def no_io(monkeypatch):
    def boom(*a, **k):
        raise AssertionError("network I/O attempted for a refused method")

    monkeypatch.setattr(socket, "create_connection", boom)
    monkeypatch.setattr(http.client.HTTPConnection, "request", boom)
    monkeypatch.setattr(http.client.HTTPSConnection, "request", boom)


@pytest.mark.parametrize("method", MUTATING)
@pytest.mark.parametrize("scheme", ["http", "https", "ws", "wss"])
def test_mutating_methods_refused_before_io(no_io, method, scheme):
    with pytest.raises(rz.RefusedMethod):
        rz.probe("host_loopback", "127.0.0.1", 5005, scheme, method)


@pytest.mark.parametrize("scheme", ["http", "ws"])
def test_log_level_with_argument_refused(no_io, scheme):
    with pytest.raises(rz.RefusedMethod):
        rz.build_request("log_level", scheme, params={"severity": "trace"})
    body = json.loads(rz.build_request("log_level", scheme))
    assert body in ({"method": "log_level", "params": [{}]}, {"id": 1, "command": "log_level"})


def test_allowlist_is_exactly_the_card_methods():
    assert set(rz.READ_ONLY_METHODS) == {"server_info", "peers", "validator_info", "log_level", "consensus_info"}
    assert set(rz.ADMIN_METHODS) | set(rz.PUBLIC_METHODS) == set(rz.READ_ONLY_METHODS)


def test_cli_refuses_mutating_method_with_no_output():
    p = subprocess.run(
        [sys.executable, "-I", str(ROOT / "pft_rpcauthz.py"), "probe", "--vantage", "x"]
        + ["--endpoint", "127.0.0.1:1:http", "--method", "stop"],
        capture_output=True,
        check=False,
        text=True,
    )
    assert p.returncode != 0 and p.stdout == "" and "RefusedMethod" in p.stderr


def test_shell_wrapper_never_chooses_methods():
    sh = (ROOT / "pft-rpcauthz.sh").read_text()
    assert "--method" not in sh  # the wrapper always uses the core's default list = READ_ONLY_METHODS


# ---------- cfg discovery ----------
def test_parse_cfg_finds_rpc_ws_ports_only():
    ports = rz.parse_cfg((HERE / "fixtures" / "node.cfg").read_text())
    assert [(p["name"], p["port"], p["protocols"]) for p in ports] == [
        ("port_rpc_admin_local", 5005, ["http"]),
        ("port_ws_admin_local", 6006, ["ws"]),
        ("port_ws_public", 6005, ["wss"]),
    ]  # peer port and the unlisted/protocol-less grpc section are not RPC/WS ports


def test_parse_cfg_server_defaults_and_comments():
    txt = "[server]\nport_a\nprotocol = http # default\nadmin = 127.0.0.1\n[port_a]\nport = 7000\nip = 0.0.0.0\n"
    (p,) = rz.parse_cfg(txt)
    assert p["protocols"] == ["http"] and p["admin"] == ["127.0.0.1"] and p["port"] == 7000


# ---------- evaluation ----------
def rec(v, m, o, port=5005, scheme="http"):
    return {"vantage": v, "port": port, "scheme": scheme, "method": m, "outcome": o, "detail": ""}


def clean_results():
    out = []
    for m in rz.READ_ONLY_METHODS:
        adm = m in rz.ADMIN_METHODS
        out += [
            rec("host_loopback", m, "denied" if adm else "allowed"),
            rec("node_net", m, "denied" if adm else "allowed"),
            rec("default_bridge", m, "unreachable"),
            rec("other_host", m, "unreachable"),
        ]
    return out


def node_ports():
    return rz.parse_cfg((HERE / "fixtures" / "node.cfg").read_text())


def test_evaluate_clean():
    assert rz.evaluate(POLICY, node_ports(), clean_results()) == ([], [])


def test_evaluate_flags_admin_allowed_on_node_net():
    r = [
        x if (x["vantage"], x["method"]) != ("node_net", "peers") else {**x, "outcome": "allowed"}
        for x in clean_results()
    ]
    f, e = rz.evaluate(POLICY, node_ports(), r)
    assert e == [] and [(x["vantage"], x["method"], x["got"]) for x in f] == [("node_net", "peers", "allowed")]


def test_evaluate_flags_default_bridge_reach():  # the sentry's BEFORE state: node on Docker's default bridge
    r = [x if x["vantage"] != "default_bridge" else {**x, "outcome": "denied"} for x in clean_results()]
    f, _ = rz.evaluate(POLICY, node_ports(), r)
    assert len(f) == 5 and {x["expected"] for x in f} == {"unreachable"}


def test_evaluate_static_planted_open_admin():
    ports = rz.parse_cfg((HERE / "fixtures" / "planted-open-admin.cfg").read_text())
    f, _ = rz.evaluate(POLICY, ports, clean_results())
    assert [(x["kind"], x["port"]) for x in f] == [
        ("static", "port_rpc_admin_local"),
        ("static", "port_ws_admin_local"),
    ]


def test_evaluate_incomplete_runs_are_errors():
    _, e = rz.evaluate(POLICY, node_ports(), [x for x in clean_results() if x["vantage"] != "other_host"])
    assert e and "other_host" in json.dumps(e)
    _, e = rz.evaluate(POLICY, node_ports(), clean_results() + [rec("node_net", "peers", "error")])
    assert e


@pytest.mark.parametrize(
    "mutate,rc",
    [
        (lambda r: r, 0),
        (lambda r: r + [rec("other_host", "server_info", "allowed")], 1),
        (lambda r: r + [rec("other_host", "server_info", "error")], 2),
    ],
)
def test_cli_exit_codes(tmp_path, mutate, rc):
    res = tmp_path / "r.jsonl"
    res.write_text("".join(json.dumps(x) + "\n" for x in mutate(clean_results())))
    p = subprocess.run(
        [sys.executable, str(ROOT / "pft_rpcauthz.py"), "evaluate", "--policy", str(ROOT / "policy" / "expected.yaml")]
        + ["--cfg", str(HERE / "fixtures" / "node.cfg"), "--results", str(res)],
        capture_output=True,
        check=False,
        text=True,
    )
    assert p.returncode == rc, p.stdout + p.stderr
    json.loads(p.stdout)
