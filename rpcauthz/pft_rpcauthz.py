#!/usr/bin/env python3
"""pft-rpcauthz core: read-only RPC/WS authorization probe, postfiatd.cfg port discovery and policy evaluation.

Stdlib only for `probe` (it also runs inside throwaway containers and on the peer host via `python3 -I -`);
`evaluate` needs PyYAML (python3-yaml) on the host that runs the checker.

Subcommands
  ports    <cfg>                               JSON list of RPC/WS ports declared in [server] of postfiatd.cfg
  probe    --vantage V --endpoint HOST:PORT:SCHEME [...] [--method M ...]
                                               one JSON line per endpoint x method: allowed / denied / unreachable /
                                               error (the target host is never printed)
  evaluate --policy P --cfg C --results R      findings JSON; exit 0 no findings, 1 findings, 2 incomplete run
"""

import argparse
import base64
import http.client
import json
import os
import socket
import ssl
import struct
import sys

# The ONLY methods this tool will ever send, and never with arguments. log_level without arguments only reads
# the current severities. Anything else (stop, connect, ledger_accept, log_level with a severity, ...) is refused
# before a socket is opened.
READ_ONLY_METHODS = ("server_info", "peers", "validator_info", "log_level", "consensus_info")
ADMIN_METHODS = ("peers", "validator_info", "log_level", "consensus_info")
PUBLIC_METHODS = ("server_info",)
DENY_ERRORS = ("noPermission", "forbidden")
UNKNOWN_ERRORS = ("unknownCmd", "invalid_API_version", "badSyntax")  # rejected before the role check
RPC_PROTOCOLS = ("http", "https", "ws", "wss")
TIMEOUT = float(os.environ.get("RPCAUTHZ_TIMEOUT", "3"))


class RefusedMethod(ValueError):
    """Raised for any method outside READ_ONLY_METHODS or any attempt to pass arguments."""


def build_request(method, scheme, params=None):
    """Return the request body for a read-only method; refuse everything else."""
    if method not in READ_ONLY_METHODS:
        raise RefusedMethod(f"method {method!r} is not in the read-only allowlist {READ_ONLY_METHODS}")
    if params:
        raise RefusedMethod(f"method {method!r}: arguments are never sent (got {params!r})")
    if scheme in ("ws", "wss"):
        return json.dumps({"id": 1, "command": method}).encode()
    return json.dumps({"method": method, "params": [{}]}).encode()


def classify_body(status, body):
    """Map an HTTP status + body (or a WS message) to allowed/denied/error."""
    if status in (401, 403):
        return "denied", f"http {status}"
    if status != 200:
        return "error", f"unexpected http {status}"
    try:
        doc = json.loads(body)
    except ValueError:
        text = body.decode(errors="replace").strip() if isinstance(body, bytes) else str(body).strip()
        if text.lower() == "forbidden":
            return "denied", "body Forbidden"
        return "error", "unparseable body"
    res = doc.get("result", doc) if isinstance(doc, dict) else {}
    err = res.get("error") or doc.get("error")
    if err in DENY_ERRORS:
        return "denied", f"error {err}"
    if res.get("status") == "success" or doc.get("status") == "success":
        return "allowed", "status success"
    if err in UNKNOWN_ERRORS:
        return "error", f"error {err}"
    if err:
        # postfiatd checks the caller's role before running the handler, so any other error (validator_info on a
        # non-validator answers invalidParams, notReady, ...) means the call was AUTHORIZED and executed.
        return "allowed", f"authorized, handler error {err}"
    return "error", "no status in answer"


def _ctx():
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE  # postfiatd serves a self-signed cert; only reachability/authz is tested
    return ctx


def _http(target, port, scheme, body):
    cls = http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
    kw = {"context": _ctx()} if scheme == "https" else {}
    conn = cls(target, port, timeout=TIMEOUT, **kw)
    try:
        conn.request("POST", "/", body=body, headers={"Content-Type": "application/json"})
        r = conn.getresponse()
        return r.status, r.read()
    finally:
        conn.close()


def _recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionResetError("connection closed by peer")
        buf += chunk
    return buf


def _ws(target, port, scheme, body):
    raw = socket.create_connection((target, port), timeout=TIMEOUT)
    sock = _ctx().wrap_socket(raw, server_hostname=target) if scheme == "wss" else raw
    try:
        key = base64.b64encode(os.urandom(16)).decode()
        sock.sendall(
            (
                f"GET / HTTP/1.1\r\nHost: {target}:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
            ).encode()
        )
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = sock.recv(1024)
            if not chunk:
                raise ConnectionResetError("closed during websocket handshake")
            head += chunk
        status = int(head.split(b" ", 2)[1])
        if status != 101:
            return status, head.split(b"\r\n\r\n", 1)[1]
        mask = os.urandom(4)
        n = len(body)
        hdr = struct.pack("!BB", 0x81, 0x80 | n) if n < 126 else struct.pack("!BBH", 0x81, 0x80 | 126, n)
        sock.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(body)))
        b0, b1 = _recv_exact(sock, 2)
        ln = b1 & 0x7F
        if ln == 126:
            ln = struct.unpack("!H", _recv_exact(sock, 2))[0]
        elif ln == 127:
            ln = struct.unpack("!Q", _recv_exact(sock, 8))[0]
        payload = _recv_exact(sock, ln)
        if b0 & 0x0F == 0x8:
            return 403, b"close frame"
        return 200, payload
    finally:
        sock.close()


def probe(vantage, target, port, scheme, method):
    """Send one read-only request and classify it. Never raises for network errors."""
    body = build_request(method, scheme)  # raises RefusedMethod before any I/O
    rec = {"vantage": vantage, "port": port, "scheme": scheme, "method": method}
    try:
        fn = _ws if scheme in ("ws", "wss") else _http
        status, answer = fn(target, port, scheme, body)
        rec["outcome"], rec["detail"] = classify_body(status, answer)
    except (ConnectionRefusedError, ConnectionResetError, ConnectionAbortedError, BrokenPipeError) as e:
        rec["outcome"], rec["detail"] = "unreachable", type(e).__name__
    except TimeoutError:
        rec["outcome"], rec["detail"] = "unreachable", "timeout"
    except http.client.RemoteDisconnected:
        rec["outcome"], rec["detail"] = "unreachable", "closed without answer"
    except ssl.SSLError as e:
        rec["outcome"], rec["detail"] = "unreachable", f"tls {e.reason}"
    except OSError as e:
        if e.errno in (113, 101, 111, 104):  # no route / net unreachable / refused / reset
            rec["outcome"], rec["detail"] = "unreachable", os.strerror(e.errno)
        else:
            rec["outcome"], rec["detail"] = "error", f"{type(e).__name__} {e.errno}"
    except (ValueError, IndexError, http.client.HTTPException) as e:
        rec["outcome"], rec["detail"] = "error", f"{type(e).__name__}"
    return rec


def parse_cfg(text):
    """Return the RPC/WS ports listed in [server], with ip/admin/protocol/secure_gateway."""
    sections, cur = {}, None
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            cur = line[1:-1].strip().lower()
            sections.setdefault(cur, [])
        elif cur is not None:
            sections[cur].append(line)
    defaults = dict(_kv(x) for x in sections.get("server", []) if "=" in x)
    ports = []
    for name in (x.strip().lower() for x in sections.get("server", []) if "=" not in x):
        kv = dict(defaults)
        kv.update(dict(_kv(x) for x in sections.get(name, []) if "=" in x))
        protos = [p.strip() for p in kv.get("protocol", "").split(",") if p.strip()]
        rpc = [p for p in protos if p in RPC_PROTOCOLS]
        if not rpc or "port" not in kv:
            continue
        ports.append(
            {
                "name": name,
                "port": int(kv["port"]),
                "ip": kv.get("ip", ""),
                "protocols": rpc,
                "admin": [a.strip() for a in kv.get("admin", "").split(",") if a.strip()],
                "secure_gateway": [a.strip() for a in kv.get("secure_gateway", "").split(",") if a.strip()],
                "admin_password": "admin_password" in kv,
            }
        )
    return ports


def _kv(line):
    k, v = line.split("=", 1)
    return k.strip().lower(), v.strip()


WILDCARDS = ("0.0.0.0", "::", "0.0.0.0/0", "::/0")


def evaluate(policy, ports, results):
    """Compare probe results with the expected policy. Returns (findings, errors)."""
    findings, errors = [], []
    allowed_admin = set(policy.get("static", {}).get("admin_allowed", ["127.0.0.1", "::1"]))
    for p in ports:
        for field in ("admin", "secure_gateway"):
            for a in p[field]:
                if a in WILDCARDS or a not in allowed_admin:
                    findings.append(
                        {
                            "kind": "static",
                            "port": p["name"],
                            "detail": f"{field} = {a} (allowed: {sorted(allowed_admin)})",
                        }
                    )
    vpol = policy["vantages"]
    seen = set()
    for r in results:
        seen.add(r["vantage"])
        if r["outcome"] == "error":
            errors.append(r)
            continue
        cls = "admin" if r["method"] in ADMIN_METHODS else "public"
        expect = vpol.get(r["vantage"], {}).get(cls)
        if expect is None:
            errors.append({**r, "detail": f"no policy for vantage {r['vantage']} / {cls}"})
            continue
        ok = {
            "any": True,
            "allow": r["outcome"] == "allowed",
            "deny": r["outcome"] in ("denied", "unreachable"),
            "unreachable": r["outcome"] == "unreachable",
        }[expect]
        if not ok:
            findings.append(
                {
                    "kind": "probe",
                    "vantage": r["vantage"],
                    "port": r["port"],
                    "scheme": r["scheme"],
                    "method": r["method"],
                    "class": cls,
                    "expected": expect,
                    "got": r["outcome"],
                }
            )
    for v in policy.get("required_vantages", []):
        if v not in seen:
            errors.append({"vantage": v, "detail": "required vantage produced no results"})
    return findings, errors


def main(argv=None):
    ap = argparse.ArgumentParser(prog="pft_rpcauthz.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("ports")
    a.add_argument("cfg")
    b = sub.add_parser("probe")
    b.add_argument("--vantage", required=True)
    b.add_argument("--endpoint", action="append", required=True, help="HOST:PORT:SCHEME, repeatable")
    b.add_argument("--method", action="append")
    c = sub.add_parser("evaluate")
    c.add_argument("--policy", required=True)
    c.add_argument("--cfg", required=True)
    c.add_argument("--results", required=True)
    args = ap.parse_args(argv)
    if args.cmd == "ports":
        with open(args.cfg) as f:
            print(json.dumps(parse_cfg(f.read())))
        return 0
    if args.cmd == "probe":
        for ep in args.endpoint:
            host, port, scheme = ep.rsplit(":", 2)
            if scheme not in RPC_PROTOCOLS:
                raise SystemExit(f"bad scheme in endpoint {ep!r}")
            for m in args.method or list(READ_ONLY_METHODS):
                print(json.dumps(probe(args.vantage, host, int(port), scheme, m)), flush=True)
        return 0
    import yaml  # host only

    with open(args.policy) as f:
        policy = yaml.safe_load(f)
    with open(args.cfg) as f:
        ports = parse_cfg(f.read())
    with open(args.results) as f:
        results = [json.loads(x) for x in f if x.strip()]
    findings, errors = evaluate(policy, ports, results)
    print(json.dumps({"findings": findings, "errors": errors, "probes": len(results)}))
    if errors:
        return 2
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
