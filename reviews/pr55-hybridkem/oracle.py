#!/usr/bin/env python3
"""Independent stdlib oracle for postfiatd PR #55 hybridkem.go (review-only).

Reads oracle.jsonl written by review_kem_test.go (TestReviewOracle) and recomputes,
without Go and without third-party packages:
  - X25519 (RFC 7748 Montgomery ladder, own code): pub = X25519(priv, 9) for both
    sides, and ss_x25519 = X25519(client_priv, server_pub) = X25519(server_priv, client_pub)
  - secret     = SHA-256(ss_x25519 || ss_mlkem)                 (hybridkem.go L131-136)
  - transcript = SHA-256(ek || server_pub || client_pub || ct)   (hybridkem.go L150-157)
  - tag        = HMAC-SHA256(secret, "hybrid-tls key confirmation" || transcript) (L140-145)
  - ss_mlkem_client == ss_mlkem_server (ML-KEM itself is not reimplemented: stated limit)
  - field lengths: ek 1184, ct 1088, X25519 keys 32, ML-KEM shared secret 32, dk seed 64
Self-test first: the two RFC 7748 section 5.2 vectors and the section 6.1 DH vector
(both public keys + shared secret), copied from rfc7748.txt L577-601 and L768-777.
Prints one ORACLE line per check class and RESULT oracle fails=N; exit 1 if N > 0.
"""
import hashlib
import hmac
import json
import sys

P = 2**255 - 19
A24 = 121665


def decode_scalar(k: bytes) -> int:
    b = bytearray(k)
    b[0] &= 248
    b[31] &= 127
    b[31] |= 64
    return int.from_bytes(b, "little")


def decode_u(u: bytes) -> int:
    b = bytearray(u)
    b[31] &= 127  # RFC 7748 5: mask the most significant bit
    return int.from_bytes(b, "little") % P


def x25519(k: bytes, u: bytes) -> bytes:
    k_int, x1 = decode_scalar(k), decode_u(u)
    x2, z2, x3, z3, swap = 1, 0, x1, 1, 0
    for t in reversed(range(255)):
        kt = (k_int >> t) & 1
        swap ^= kt
        if swap:
            x2, x3, z2, z3 = x3, x2, z3, z2
        swap = kt
        a, b = (x2 + z2) % P, (x2 - z2) % P
        aa, bb = a * a % P, b * b % P
        e = (aa - bb) % P
        c, d = (x3 + z3) % P, (x3 - z3) % P
        da, cb = d * a % P, c * b % P
        x3 = (da + cb) ** 2 % P
        z3 = x1 * (da - cb) ** 2 % P
        x2 = aa * bb % P
        z2 = e * (aa + A24 * e) % P
    if swap:
        x2, x3, z2, z3 = x3, x2, z3, z2
    return (x2 * pow(z2, P - 2, P) % P).to_bytes(32, "little")


BASE = (9).to_bytes(32, "little")
LABEL = b"hybrid-tls key confirmation"


def selftest() -> int:
    fails = 0
    vecs = [  # RFC 7748 section 5.2 (rfc7748.txt L577-601, sha256 279ca0ec...596ad3)
        ("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4",
         "e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c",
         "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552"),
        ("4b66e9d4d1b4673c5ad22691957d6af5c11b6421e0ea01d42ca4169e7918ba0d",
         "e5210f12786811d3f4b7959d0538ae2c31dbe7106fc03c3efc4cd549c715a493",
         "95cbde9476e8907d7aade45cb4b873f88b595a68799fa152e6f8f7647aac7957"),
    ]
    for k, u, want in vecs:
        got = x25519(bytes.fromhex(k), bytes.fromhex(u)).hex()
        fails += got != want
    a = bytes.fromhex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
    b = bytes.fromhex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
    shared = "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"
    pa, pb = x25519(a, BASE), x25519(b, BASE)  # RFC 7748 section 6.1 (rfc7748.txt L768-777)
    fails += pa.hex() != "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"
    fails += pb.hex() != "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"
    fails += x25519(a, pb).hex() != shared or x25519(b, pa).hex() != shared
    print(f"ORACLE selftest rfc7748 checks=5 fails={fails}")
    return fails


def check(rec: dict) -> list:
    g = {k: bytes.fromhex(v) for k, v in rec.items() if isinstance(v, str)}
    bad = []
    lens = {"ek": 1184, "ct": 1088, "server_priv": 32, "server_pub": 32, "client_priv": 32,
            "client_pub": 32, "ss_x25519": 32, "ss_mlkem_client": 32, "secret": 32,
            "transcript": 32, "tag": 32, "dk_seed": 64}
    bad += [f"len:{k}={len(g[k])}" for k, n in lens.items() if len(g[k]) != n]
    if x25519(g["server_priv"], BASE) != g["server_pub"]:
        bad.append("server_pub")
    if x25519(g["client_priv"], BASE) != g["client_pub"]:
        bad.append("client_pub")
    if x25519(g["client_priv"], g["server_pub"]) != g["ss_x25519"]:
        bad.append("ss_x25519:client")
    if x25519(g["server_priv"], g["client_pub"]) != g["ss_x25519"]:
        bad.append("ss_x25519:server")
    if g["ss_mlkem_client"] != g["ss_mlkem_server"]:
        bad.append("ss_mlkem")
    secret = hashlib.sha256(g["ss_x25519"] + g["ss_mlkem_client"]).digest()
    if secret != g["secret"]:
        bad.append("secret")
    th = hashlib.sha256(g["ek"] + g["server_pub"] + g["client_pub"] + g["ct"]).digest()
    if th != g["transcript"]:
        bad.append("transcript")
    tag = hmac.new(secret, LABEL + th, hashlib.sha256).digest()
    if tag != g["tag"]:
        bad.append("tag")
    if rec.get("go_oracle_ok") is not True:
        bad.append("go_oracle_ok")
    return bad


def main() -> int:
    path = sys.argv[1]
    fails = selftest()
    runs = 0
    by_kind: dict = {}
    distinct = {"ek": set(), "ct": set(), "client_pub": set(), "tag": set()}
    with open(path, encoding="ascii") as fh:
        for line in fh:
            rec = json.loads(line)
            runs += 1
            for k, seen in distinct.items():
                seen.add(rec[k])
            for b in check(rec):
                by_kind[b] = by_kind.get(b, 0) + 1
                print(f"ORACLE mismatch run={rec['i']} check={b}")
    mism = sum(by_kind.values())
    print(f"ORACLE python runs={runs} checks_per_run=21 mismatches={mism} by_check={json.dumps(by_kind, sort_keys=True)}")
    print("ORACLE distinct " + " ".join(f"{k}={len(v)}" for k, v in distinct.items()))
    want = int(sys.argv[2]) if len(sys.argv) > 2 else runs
    fails += mism + (runs != want) + any(len(v) != runs for v in distinct.values())
    print(f"RESULT oracle fails={fails}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
