"""Read every message of a gen54.js matrix with one tree's Python open_envelope (default options).

ML-DSA-65 signatures are checked with dilithium-py. The SDK leaves X-Wing decapsulation to a callback; this one
returns the recorded shared secret only for the exact recorded ciphertext of that message (anything else raises).
Prints one "ROW <id> <vis> <hs> <es> <wrap> py <opens|refuses> <error>" line per message.
Usage: python -I read_py.py <tree> <matrix.json>
"""
import base64
import json
import sys

sys.path.insert(0, sys.argv[1] + "/python")
from dilithium_py.ml_dsa import ML_DSA_65
from postfiat_rpc import message_protocol as mp

m = json.load(open(sys.argv[2], encoding="utf-8"))
for x in m["messages"]:
    def decap(ct: bytes, x=x) -> bytes:
        if x["xwing_ciphertext_hex"] is None or ct.hex() != x["xwing_ciphertext_hex"]:
            raise RuntimeError("unexpected ciphertext")
        return bytes.fromhex(x["kem_shared_hex"])

    try:
        r = mp.open_envelope(
            base64.b64decode(x["envelope_base64"]),
            verify_signature_fn=lambda pre, sig, pk: ML_DSA_65.verify(pk, pre, sig),
            recipient_key_id=bytes.fromhex(m["recipient_key_id_hex"]),
            xwing_decap_fn=decap,
        )
        res = "opens -" if r.plaintext_body == b"hello" else "WRONG_PLAINTEXT -"
    except Exception as e:  # noqa: BLE001 - every refusal is recorded with its class
        res = f"refuses {type(e).__name__}: {e}"
    es = "-" if x["encryption_suite"] is None else x["encryption_suite"]
    print(f"ROW {x['id']} {x['visibility']} {x['header_suite']} {es} {x['wrap'] or '-'} py {res}")
