"""Mutants of the four refusal clauses PR #890 adds (Python open_envelope and JS openEnvelope).

Each mutant is (id, file, old, new, intent). `old` must occur exactly once in the file at the PR head.
Usage: python3 -I mutants.py list
       python3 -I mutants.py apply <tree> <id>    (prints the changed line; the tree must be clean)
"""
import sys
from pathlib import Path

PY = "python/postfiat_rpc/message_protocol.py"
JS = "wallet-proxy/message-protocol.js"
XW = "CipherSuite.XWING_XCHACHA20_POLY1305"
LEG = "CipherSuite.LEGACY_X25519_XCHACHA20_POLY1305"
# seal_envelope has the same `if` line (it refuses to write 0); the opener's is the one followed by this raise.
VIS_IF = "if header.visibility not in (Visibility.PUBLIC, Visibility.PRIVATE, Visibility.SEALED):"
VIS_OLD = VIS_IF + '\n        raise MessageProtocolError(f"unsupported MessageHeader.visibility: {int(header.visibility)}")'
MUTANTS = [
    ("P1", PY, VIS_OLD, VIS_OLD.replace(VIS_IF, "if False:"), "drop the unset-visibility refusal"),
    ("P2", PY, VIS_OLD, VIS_OLD.replace(VIS_IF, "if header.visibility == Visibility.UNSPECIFIED:"),
     "refuse only 0 (unknown ints already fail in decode)"),
    ("P3", PY, "if header.cipher_suite != required_suite:", "if False:", "drop the signed-header suite check"),
    ("P4", PY, "if header.cipher_suite != required_suite:",
     f"if header.cipher_suite not in (required_suite, {LEG}):", "signed header also accepts suite 3"),
    ("P5", PY, "if header.cipher_suite != required_suite:",
     "if header.cipher_suite not in (required_suite, CipherSuite.UNSPECIFIED):", "signed header also accepts suite 0"),
    ("P6", PY, f"CipherSuite.NONE if header.visibility == Visibility.PUBLIC else {XW}",
     f"CipherSuite.NONE if header.visibility != Visibility.PRIVATE else {XW}", "SEALED mapped to suite 1"),
    ("P7", PY, "if enc_header.cipher_suite != required_suite:", "if False:", "drop the encryption-header suite check"),
    ("P8", PY, "if enc_header.cipher_suite != required_suite:",
     f"if enc_header.cipher_suite not in (required_suite, {LEG}):", "encryption header also accepts suite 3"),
    ("P9", PY, "if enc_header.cipher_suite != required_suite:", "if enc_header.cipher_suite != header.cipher_suite:",
     "compare with the signed-header suite (already equal to required_suite)"),
    ("J1", JS, "if (header.cipher_suite !== requiredSuite) {", "if (false) {", "drop the signed-header suite check"),
    ("J2", JS, "if (header.cipher_suite !== requiredSuite) {",
     f"if (header.cipher_suite !== requiredSuite && header.cipher_suite !== {LEG}) {{", "signed header also accepts suite 3"),
    ("J3", JS, "if (header.cipher_suite !== requiredSuite) {",
     "if (header.cipher_suite !== requiredSuite && header.cipher_suite !== CipherSuite.UNSPECIFIED) {",
     "signed header also accepts suite 0"),
    ("J4", JS, f"header.visibility === Visibility.PUBLIC ? CipherSuite.NONE : {XW}",
     f"header.visibility !== Visibility.PRIVATE ? CipherSuite.NONE : {XW}", "SEALED mapped to suite 1"),
    ("J5", JS, "if (encryptionHeader.cipher_suite !== requiredSuite) {", "if (false) {",
     "drop the encryption-header suite check"),
    ("J6", JS, "if (encryptionHeader.cipher_suite !== requiredSuite) {",
     f"if (encryptionHeader.cipher_suite !== requiredSuite && encryptionHeader.cipher_suite !== {LEG}) {{",
     "encryption header also accepts suite 3"),
    ("J7", JS, "if (encryptionHeader.cipher_suite !== requiredSuite) {",
     "if (encryptionHeader.cipher_suite !== requiredSuite && encryptionHeader.cipher_suite !== 9) {",
     "encryption header also accepts unknown suite 9"),
]


def main() -> int:
    if sys.argv[1:2] == ["list"]:
        for m in MUTANTS:
            print(f"MUTANT_SPEC {m[0]} {m[1]} | {m[4]}\n  old: {m[2]}\n  new: {m[3]}")
        return 0
    if len(sys.argv) != 4 or sys.argv[1] != "apply":
        print(__doc__, file=sys.stderr)
        return 2
    tree, mid = Path(sys.argv[2]), sys.argv[3]
    m = next((m for m in MUTANTS if m[0] == mid), None)
    if m is None:
        print(f"unknown mutant {mid}", file=sys.stderr)
        return 2
    path = tree / m[1]
    text = path.read_text(encoding="utf-8")
    if text.count(m[2]) != 1:
        print(f"{mid}: old text occurs {text.count(m[2])} times in {m[1]}", file=sys.stderr)
        return 2
    text = text.replace(m[2], m[3])
    path.write_text(text, encoding="utf-8")
    first = m[3].splitlines()[0]
    line = text[: text.index(m[3])].count("\n") + 1
    assert first in text.splitlines()[line - 1]
    print(f"MUTANT_APPLIED {mid} {m[1]}:{line}: {text.splitlines()[line - 1].strip()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
