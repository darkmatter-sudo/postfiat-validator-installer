#!/usr/bin/env python3
"""Single-site mutants of hybridkem.go at PR #55 head 9c072f40 (review-only).

usage: mutants.py list
       mutants.py check FILE        every OLD text occurs exactly once in FILE
       mutants.py apply ID FILE     rewrite FILE in place with mutant ID
Each spec: id, hybridkem.go line(s) at 9c072f40, old text, new text, prediction
(K = killed by the PR's own tests, S = survives them), and the review check
expected to detect it.
"""
import sys
from pathlib import Path

MUTANTS = [
    ("M01", "L225", "flight.ciphertext[0] ^= 0x01", "flight.ciphertext[0] ^= 0x00", "K",
     "TestHybridKEMTamperedCiphertext"),
    ("M02", "L227", "flight.x25519Pub[0] ^= 0x01", "flight.x25519Pub[0] ^= 0x00", "K",
     "TestHybridKEMTamperedX25519"),
    ("M03", "L229", "flight.tag[0] ^= 0x01", "flight.tag[0] ^= 0x00", "K",
     "TestHybridKEMTamperedConfirmationTag"),
    ("M04", "L231", "flight.ciphertext = flight.ciphertext[:10]", "flight.ciphertext = flight.ciphertext[:]", "K",
     "TestHybridKEMTruncatedCiphertext"),
    ("M05", "L267", "if !hmac.Equal(want, flight.tag) {", "if false && !hmac.Equal(want, flight.tag) {", "K",
     "TestHybridKEMTampered{Ciphertext,X25519,ConfirmationTag}"),
    ("M06", "L270", "result.ConfirmationOK = true", "result.ConfirmationOK = false", "K",
     "TestHybridKEMUntampered"),
    ("M07", "L249", "result.DecapsulationError = err", "result.DecapsulationError = nil", "K",
     "TestHybridKEMTruncatedCiphertext"),
    ("M08", "L249-250", "result.DecapsulationError = err\n\tif err != nil {",
     "result.DecapsulationError = err\n\tif false {", "K", "TestHybridKEMTruncatedCiphertext"),
    ("M09", "L176", "result.Decision.FailureClass = FailureTLS", "result.Decision.FailureClass = FailureTransport", "K",
     "TestHybridKEMTamperedCiphertext, TestHybridKEMTruncatedCiphertext"),
    ("M10", "L178", "result.Decision.Error = err.Error()", "result.Decision.Error = \"\"", "K",
     "TestHybridKEMTamperedCiphertext"),
    ("M11", "L183", "logger.Log(result.Decision)", "_ = result.Decision", "K",
     "TestHybridKEMTamperedCiphertext"),
    ("M12", "L133", "h.Write(ssX25519)", "_ = ssX25519", "S",
     "review TestReviewOracle (secret) + oracle.py check=secret"),
    ("M13", "L134", "h.Write(ssKEM)", "_ = ssKEM", "S",
     "review TestReviewOracle (secret) + oracle.py check=secret"),
    ("M14", "L133-134", "h.Write(ssX25519)\n\th.Write(ssKEM)", "h.Write(ssKEM)\n\th.Write(ssX25519)", "S",
     "review TestReviewOracle (secret) + oracle.py check=secret"),
    ("M15", "L142", "\"hybrid-tls key confirmation\"", "\"hybrid-tls key-confirmation\"", "S",
     "review TestReviewOracle (tag) + oracle.py check=tag"),
    ("M16", "L152", "h.Write(serverEK)", "_ = serverEK", "S",
     "review TestReviewOracle (transcript) + oracle.py check=transcript"),
    ("M17", "L154", "h.Write(clientX25519Pub)", "_ = clientX25519Pub", "S",
     "review TestReviewEdges E10 (client_pub[31]^=0x80 accepted) + TestReviewOracle (transcript)"),
    ("M18", "L155", "h.Write(ciphertext)", "_ = ciphertext", "S",
     "review TestReviewOracle (transcript) + oracle.py check=transcript"),
]


def main() -> int:
    cmd = sys.argv[1]
    if cmd == "list":
        for m in MUTANTS:
            print(f"MUTANT_SPEC {m[0]} {m[1]} predict={m[4]} old={m[2]!r} new={m[3]!r} detector={m[5]}")
        return 0
    if cmd == "check":
        src = Path(sys.argv[2]).read_text(encoding="utf-8")
        stale = [m[0] for m in MUTANTS if src.count(m[2]) != 1]
        print(f"MUTANTS total={len(MUTANTS)} stale={len(stale)} {' '.join(stale)}".rstrip())
        return 1 if stale else 0
    if cmd == "apply":
        mid, path = sys.argv[2], sys.argv[3]
        m = next(x for x in MUTANTS if x[0] == mid)
        src = Path(path).read_text(encoding="utf-8")
        if src.count(m[2]) != 1:
            print(f"MUTANT {mid} stale")
            return 2
        Path(path).write_text(src.replace(m[2], m[3]), encoding="utf-8")
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
