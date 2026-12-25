#!/usr/bin/env python3
"""Independent recompute of PR #891's recovery-phrase vectors with the Python standard library only.

Usage: vectors.py VECTORS_JSON WORDLIST [BACKUP_DIR]
       vectors.py anchor TREZOR_VECTORS_JSON WORDLIST   (checks this file's checksum + PBKDF2 code against every
                                                        24-word English vector of trezor/python-mnemonic)
  VECTORS_JSON  docs/fixtures/wallets/recovery-phrase-vectors-v1.json at the PR head
  WORDLIST      BIP-39 english.txt (bitcoin/bips, sha256 2f5eed53...)
  BACKUP_DIR    optional: holds root-<i>.json and day-<i>.json written by restore-phrase for case i;
                the recomputed root entropy / everyday seed must equal the backup fields byte for byte,
                and the backup SHA-256 must equal the vector's.

Nothing here comes from the PR's code: BIP-39 checksum from the word list, NFKD from unicodedata, PBKDF2 from
hashlib.pbkdf2_hmac (and a second hand-written loop over hmac), HKDF-SHA-384 (RFC 5869) from hmac. Only the
constants are taken from the specification (docs/specs/wallet-v1.md section 3.4), printed below.
Prints one VEC line per case with the raw values and ends with "VECTORS fails=N".
"""
import hashlib
import hmac
import json
import os
import sys
import unicodedata

SALT = b"postfiat/unified-bip39-kdf/v1/hkdf-salt"
ROOT_ROLE = b"postfiat/SLH-DSA-root/hardened/v2"
EVERYDAY_ROLE = b"postfiat/ML-DSA-87/hardened/v2"
HARDENED = 1 << 31


def words_of(phrase, wordlist):
    """NFKD, split on whitespace, ASCII-lowercase, check 24 words and the 8-bit checksum."""
    words = unicodedata.normalize("NFKD", phrase).split()
    if len(words) != 24:
        raise ValueError("expected 24 words, found %d" % len(words))
    words = [w.lower() for w in words]
    bits = ""
    for i, w in enumerate(words):
        if w not in wordlist:
            raise ValueError("word %d is not in the English word list" % (i + 1))
        bits += format(wordlist.index(w), "011b")
    entropy = int(bits[:256], 2).to_bytes(32, "big")
    if format(hashlib.sha256(entropy).digest()[0], "08b") != bits[256:]:
        raise ValueError("checksum")
    return " ".join(words)


def pbkdf2_by_hand(password, salt):
    u = hmac.new(password, salt + (1).to_bytes(4, "big"), hashlib.sha512).digest()
    out = bytearray(u)
    for _ in range(2047):
        u = hmac.new(password, u, hashlib.sha512).digest()
        out = bytearray(a ^ b for a, b in zip(out, u, strict=True))
    return bytes(out)


def seed_of(phrase, passphrase, wordlist):
    norm = words_of(phrase, wordlist).encode()
    salt = b"mnemonic" + unicodedata.normalize("NFKD", passphrase).encode()
    a = hashlib.pbkdf2_hmac("sha512", norm, salt, 2048)
    b = pbkdf2_by_hand(norm, salt)
    if a != b:
        raise AssertionError("pbkdf2_hmac and the hand loop disagree")
    return a


def framed(*parts):
    return b"".join(len(p).to_bytes(4, "big") + p for p in parts)


def child(seed, role, chain_id, account_index):
    prk = hmac.new(SALT, seed, hashlib.sha384).digest()  # HKDF-Extract
    info = framed(role, b"chain-bound", chain_id.encode(), (account_index | HARDENED).to_bytes(4, "big"),
                  HARDENED.to_bytes(4, "big"))
    return hmac.new(prk, info + b"\x01", hashlib.sha384).digest()[:32]  # HKDF-Expand, one block, L=32


def anchor(path, wordlist_path):
    wordlist = open(wordlist_path, encoding="utf-8").read().split()
    rows = [v for v in json.load(open(path, encoding="utf-8"))["english"] if len(v[1].split()) == 24]
    bad = 0
    for entropy, phrase, seed, _ in rows:
        got = seed_of(phrase, "TREZOR", wordlist).hex()
        ok = got == seed
        bad += not ok
        print("ANCHOR entropy=%s seed=%s expected=%s %s" % (entropy, got, seed, "ok" if ok else "FAIL"))
    print("ANCHOR vectors=%d fails=%d" % (len(rows), bad))
    return 1 if bad or not rows else 0


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "anchor":
        return anchor(sys.argv[2], sys.argv[3])
    if len(sys.argv) not in (3, 4):
        print(__doc__, file=sys.stderr)
        return 2
    cases = json.load(open(sys.argv[1], encoding="utf-8"))["cases"]
    wordlist = open(sys.argv[2], encoding="utf-8").read().split()
    bdir = sys.argv[3] if len(sys.argv) == 4 else None
    print("wordlist words=%d sha256=%s" % (len(wordlist), hashlib.sha256(open(sys.argv[2], "rb").read()).hexdigest()))
    print("constants salt=%r root_role=%r everyday_role=%r hardened=0x%08x" % (SALT, ROOT_ROLE, EVERYDAY_ROLE, HARDENED))
    fails = 0
    for i, c in enumerate(cases):
        seed = seed_of(c["phrase"], c["passphrase"], wordlist)
        root = child(seed, ROOT_ROLE, c["chain_id"], c["account_index"])
        day = child(seed, EVERYDAY_ROLE, c["chain_id"], c["account_index"])
        row = "VEC %d chain=%s index=%d passphrase=%r seed64=%s root_entropy=%s everyday_seed=%s" % (
            i, c["chain_id"], c["account_index"], c["passphrase"], seed.hex(), root.hex(), day.hex())
        if bdir and not all(os.path.exists(os.path.join(bdir, "%s-%d.json" % (k, i))) for k in ("root", "day")):
            fails += 1
            row += " match=FAIL:backup-missing (restore-phrase wrote no backup for this case)"
        elif bdir:
            rb = open(os.path.join(bdir, "root-%d.json" % i), "rb").read()
            db = open(os.path.join(bdir, "day-%d.json" % i), "rb").read()
            rj, dj = json.loads(rb), json.loads(db)
            got = {
                "entropy": bytes(rj["entropy"]) == root,
                "seed": bytes(dj["seed"]) == day,
                "address": rj["address"] == c["address"],
                "root_sha": hashlib.sha256(rb).hexdigest() == c["root_backup_sha256"],
                "day_sha": hashlib.sha256(db).hexdigest() == c["everyday_backup_sha256"],
                "chain": rj["chain_id"] == c["chain_id"],
            }
            bad = [k for k, v in got.items() if not v]
            fails += bool(bad)
            row += " backup_entropy=%s backup_seed=%s root_sha256=%s day_sha256=%s address=%s match=%s" % (
                bytes(rj["entropy"]).hex(), bytes(dj["seed"]).hex(), hashlib.sha256(rb).hexdigest(),
                hashlib.sha256(db).hexdigest(), rj["address"], "all" if not bad else "FAIL:" + ",".join(bad))
        print(row)
    print("VECTORS cases=%d fails=%d" % (len(cases), fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
