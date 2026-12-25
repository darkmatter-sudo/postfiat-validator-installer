#!/usr/bin/env python3
"""Fail-safe edge matrix for PR #891's create-phrase / restore-phrase / verify-phrase.

Usage: edge.py BINARY VECTORS_JSON WORDLIST
  BINARY        postfiat-root-account built from the tree under test
  VECTORS_JSON  docs/fixtures/wallets/recovery-phrase-vectors-v1.json of that tree
  WORDLIST      BIP-39 english.txt (for the length-boundary phrases and the reference PBKDF2)

Runs as a normal user in a throwaway container without network. Every row prints the raw values it judges
(rc, stdout, stderr, file names with mode and sha256, compared addresses/bytes) and "ok" or "FAIL" against the
expected behaviour written next to it. Ends with "EDGE rows=N fails=M"; exit 1 when M > 0.
All phrases are public test phrases (the vectors, or made up here). Never fund any of them.
"""
import hashlib
import json
import os
import random
import subprocess
import sys
import tempfile
import unicodedata

GEN = "01" * 48
CHAIN = "postfiat-devnet-2"
BIN, VEC, WL = sys.argv[1:4] if len(sys.argv) == 4 else (None, None, None)
rows = fails = 0
leaks = []  # (row, text) for every refusal whose stderr repeats a secret


def sha(b):
    return hashlib.sha256(b).hexdigest()


def run(d, args, stdin=b"", prefix=()):
    p = subprocess.run([BIN, *prefix, *args], cwd=d, input=stdin, capture_output=True, timeout=120)
    return p.returncode, p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace")


def listing(d):
    out = []
    for root, dirs, files in os.walk(d):
        for n in sorted(dirs + files):
            p = os.path.join(root, n)
            st = os.lstat(p)
            rel = os.path.relpath(p, d)
            if os.path.islink(p):
                out.append("%s->%s" % (rel, os.readlink(p)))
            elif os.path.isdir(p):
                out.append("%s/:%o" % (rel, st.st_mode & 0o777))
            else:
                out.append("%s:%o:%s" % (rel, st.st_mode & 0o777, sha(open(p, "rb").read())[:16]))
    return out


def row(name, expect, good, **raw):
    global rows, fails
    rows += 1
    fails += not good
    vals = " ".join("%s=%r" % kv for kv in raw.items())
    print("EDGE %s %s | expect: %s | %s" % (name, "ok  " if good else "FAIL", expect, vals))


def secrets_absent(name, err, secrets):
    hit = [s for s in secrets if s.lower() in err.lower()]
    if hit:
        leaks.append((name, hit))
    return not hit


def phrase_cmd(cmd, words, outs, opts=(), chain=CHAIN):
    return [cmd, chain, GEN, "1", words, *outs, *opts]


def refused(name, expect_msg, d, args, stdin=b"", secrets=(), before=None, prefix=()):
    before = listing(d) if before is None else before
    rc, out, err = run(d, args, stdin, prefix)
    after = listing(d)
    good = rc == 1 and out == "" and expect_msg in err and after == before and secrets_absent(name, err, secrets)
    row(name, "rc 1, stderr has %r, no file change, no secret in stderr" % expect_msg, good, rc=rc, stdout=out,
        stderr=err.strip()[:160], files_before=before, files_after=after)


def address_of(d, words_text, opts=(), stdin=b"", chain=CHAIN, words_arg="w"):
    if words_arg != "-":
        open(os.path.join(d, words_arg), "w", encoding="utf-8", newline="").write(words_text)
    rc, out, err = run(d, phrase_cmd("restore-phrase", words_arg, ["r.json", "d.json"], opts, chain), stdin)
    files = {}
    for n in ("r.json", "d.json"):
        p = os.path.join(d, n)
        if os.path.exists(p):
            files[n] = open(p, "rb").read()
            os.unlink(p)
    return rc, out.strip(), err.strip(), files


def valid_phrase(wordlist, target_len, rnd):
    """A checksummed 24-word phrase whose ASCII length is exactly target_len."""
    for _ in range(200000):
        first = [rnd.choice(wordlist) for _ in range(23)]
        for hi in range(8):
            bits = "".join(format(wordlist.index(w), "011b") for w in first) + format(hi, "03b")
            ent = int(bits, 2).to_bytes(32, "big")
            last = wordlist[int(format(hi, "03b") + format(hashlib.sha256(ent).digest()[0], "08b"), 2)]
            text = " ".join(first + [last])
            if len(text) == target_len:
                return text
    raise RuntimeError("no phrase of length %d" % target_len)


def ref_entropy(words, passphrase, index, chain=CHAIN):
    """Reference root entropy: hashlib.pbkdf2_hmac + HKDF-SHA-384 by hand (same formula as vectors.py)."""
    import hmac
    seed = hashlib.pbkdf2_hmac("sha512", words.encode(), b"mnemonic" + passphrase.encode(), 2048)
    prk = hmac.new(b"postfiat/unified-bip39-kdf/v1/hkdf-salt", seed, hashlib.sha384).digest()
    info = b"".join(len(p).to_bytes(4, "big") + p for p in (
        b"postfiat/SLH-DSA-root/hardened/v2", b"chain-bound", chain.encode(),
        (index | 1 << 31).to_bytes(4, "big"), (1 << 31).to_bytes(4, "big")))
    return hmac.new(prk, info + b"\x01", hashlib.sha384).digest()[:32]


def main():
    if BIN is None:
        print(__doc__, file=sys.stderr)
        return 2
    cases = json.load(open(VEC, encoding="utf-8"))["cases"]
    wordlist = open(WL, encoding="utf-8").read().split()
    v0, v1, v4, v5 = cases[0], cases[1], cases[4], cases[5]
    abandon = v0["phrase"]
    # Tokens that no fixed message contains (a BIP-39 word such as "word" can appear in a message itself):
    # the words of the refused phrases and passphrases used below, matched case-insensitively.
    secrets = ["abandon", "abandom", "zebra", "about", "trezor", "hamster"]
    os.umask(0o022)

    def fresh():
        return tempfile.mkdtemp(prefix="e-")

    print("binary sha256=%s" % sha(open(BIN, "rb").read()))

    # --- refused inputs: message, no file, no secret ---
    d = fresh()
    w = abandon.split()
    for name, text, msg in [
        ("E01-unknown-word-5", " ".join(w[:4] + ["abandom"] + w[5:]), "word 5 is not in the English word list"),
        ("E02-bad-checksum", " ".join(w[:23] + ["zebra"]), "fail their checksum"),
        ("E03-23-words", " ".join(w[:23]), "expected 24 words, found 23"),
        ("E04-25-words", " ".join(w + ["art"]), "expected 24 words, found 25"),
        ("E05-12-word-valid-bip39", " ".join(["abandon"] * 11 + ["about"]), "expected 24 words, found 12"),
    ]:
        open(os.path.join(d, "w"), "w").write(text)
        refused(name, msg, d, phrase_cmd("restore-phrase", "w", ["r.json", "d.json"]), secrets=secrets)
        refused(name + "-verify", msg, d, phrase_cmd("verify-phrase", "w", [v0["address"]]), secrets=secrets)

    # --- input normalisation that must give the SAME wallet ---
    d = fresh()
    messy = "\t" + v4["phrase"].upper().replace(" ", "  \t ") + "\r\n"
    rc, out, err, _ = address_of(d, messy)
    row("E06-upper-tabs-crlf-words", "rc 0, address = vector 4 address", rc == 0 and out == v4["address"],
        rc=rc, address=out, vector4=v4["address"])
    nfd = unicodedata.normalize("NFD", v5["passphrase"])
    nfc = unicodedata.normalize("NFC", v5["passphrase"])
    for tag, pw in (("nfc", nfc), ("nfd", nfd)):
        open(os.path.join(d, "p"), "w", encoding="utf-8").write(pw + "\n")
        rc, out, err, _ = address_of(d, v5["phrase"], ["--passphrase-file", "p", "--account-index", "7"])
        row("E07-passphrase-%s" % tag, "rc 0, address = vector 5 address", rc == 0 and out == v5["address"],
            rc=rc, passphrase_utf8_hex=pw.encode().hex(), address=out, vector5=v5["address"])
    for tag, raw in (("crlf", "TREZOR\r\n"), ("no-newline", "TREZOR")):
        open(os.path.join(d, "p"), "w", newline="").write(raw)
        rc, out, err, _ = address_of(d, abandon, ["--passphrase-file", "p"])
        row("E08-passphrase-%s" % tag, "rc 0, address = vector 1 (TREZOR) address", rc == 0 and out == v1["address"],
            rc=rc, file_bytes=raw, address=out, vector1=v1["address"])

    # --- passphrase differences that give a DIFFERENT wallet without error (documented in --help) ---
    for tag, raw in (("trailing-space", "TREZOR \n"), ("lowercase", "trezor\n")):
        open(os.path.join(d, "p"), "w", newline="").write(raw)
        rc, out, err, _ = address_of(d, abandon, ["--passphrase-file", "p"])
        row("E09-passphrase-%s" % tag, "rc 0 and a different address than vector 1 (documented: compare the address)",
            rc == 0 and out.startswith("pf") and out != v1["address"], rc=rc, file_bytes=raw, address=out,
            vector1=v1["address"], stderr=err[:60])

    # --- passphrase refusals ---
    for tag, raw, msg in (("bom", "﻿TREZOR\n", "one line of text"), ("tab", "TRE\tZOR\n", "one line of text"),
                          ("nul", "TREZOR\x00\n", "one line of text"), ("empty", "\n", "one line of text"),
                          ("two-lines", "TREZOR\nTREZOR\n", "one line of text"),
                          ("cr-inside", "TRE\rZOR\n", "one line of text")):
        d = fresh()
        open(os.path.join(d, "w"), "w").write(abandon)
        open(os.path.join(d, "p"), "w", newline="").write(raw)
        refused("E10-passphrase-%s" % tag, msg, d,
                phrase_cmd("restore-phrase", "w", ["r.json", "d.json"], ["--passphrase-file", "p"]), secrets=secrets)

    # --- passphrase length after NFKD: 4096 ok, 4097 refused, NFC under / NFKD over refused ---
    for tag, pw, ok in (("4096-ascii", "a" * 4096, True), ("4097-ascii", "a" * 4097, False),
                        ("nfc-2732B-nfkd-4098B", "ä" * 1366, False)):
        d = fresh()
        open(os.path.join(d, "p"), "w", encoding="utf-8").write(pw + "\n")
        if ok:
            rc, out, err, files = address_of(d, abandon, ["--passphrase-file", "p"])
            exp = ref_entropy(" ".join(abandon.split()), pw, 0)
            got = bytes(json.loads(files["r.json"])["entropy"]) if "r.json" in files else b""
            row("E11-passphrase-%s" % tag, "rc 0, backup entropy = reference PBKDF2/HKDF", rc == 0 and got == exp,
                rc=rc, nfc_bytes=len(pw.encode()), nfkd_bytes=len(unicodedata.normalize("NFKD", pw).encode()),
                entropy=got.hex(), reference=exp.hex())
        else:
            open(os.path.join(d, "w"), "w").write(abandon)
            print("  E11-%s nfc_bytes=%d nfkd_bytes=%d" % (tag, len(pw.encode()),
                                                         len(unicodedata.normalize("NFKD", pw).encode())))
            refused("E11-passphrase-%s" % tag, "passphrase is too long", d,
                    phrase_cmd("restore-phrase", "w", ["r.json", "d.json"], ["--passphrase-file", "p"]))

    # --- secret input size and encoding ---
    d = fresh()
    pad16384 = abandon + " " * (16384 - len(abandon))
    rc, out, err, _ = address_of(d, pad16384)
    row("E12-words-16384-bytes", "rc 0, address = vector 0", rc == 0 and out == v0["address"], rc=rc,
        file_bytes=len(pad16384), address=out)
    open(os.path.join(d, "w"), "w").write(pad16384 + " ")
    refused("E12-words-16385-bytes", "input is too large", d, phrase_cmd("restore-phrase", "w", ["r.json", "d.json"]))
    open(os.path.join(d, "w"), "wb").write(abandon.encode() + b"\xff")
    refused("E13-words-not-utf8", "must be UTF-8 text", d, phrase_cmd("restore-phrase", "w", ["r.json", "d.json"]))
    refused("E14-words-path-is-the-phrase", "cannot read the words or passphrase", d,
            phrase_cmd("restore-phrase", abandon, ["r.json", "d.json"]), secrets=secrets)

    # --- account index ---
    d = fresh()
    for tag, idx, ok in (("2147483647", "2147483647", True), ("2147483648", "2147483648", False),
                         ("4294967295", "4294967295", False), ("minus-1", "-1", False), ("plus-1", "+1", None),
                         ("abc", "abc", False)):
        if ok is False:
            open(os.path.join(d, "w"), "w").write(abandon)
            msg = "account index exceeds 31 bits" if idx.isdigit() else "invalid unsigned integer"
            refused("E15-index-%s" % tag, msg, d,
                    phrase_cmd("restore-phrase", "w", ["r.json", "d.json"], ["--account-index", idx]))
        else:
            rc, out, err, files = address_of(d, abandon, ["--account-index", idx])
            n = int(idx)
            exp = ref_entropy(" ".join(abandon.split()), "", n)
            got = bytes(json.loads(files["r.json"])["entropy"]) if "r.json" in files else b""
            row("E15-index-%s" % tag, "rc 0, backup entropy = reference for index %d" % n, rc == 0 and got == exp,
                rc=rc, address=out, entropy=got.hex(), reference=exp.hex())
    # repeated options: the last one wins (no refusal)
    rc1, a1, _, _ = address_of(d, abandon, ["--account-index", "1"])
    rcx, ax, _, _ = address_of(d, abandon, ["--account-index", "0", "--account-index", "1"])
    row("E16-repeated-account-index", "observed: accepted, last value wins (address = index 1)",
        rc1 == 0 and rcx == 0 and ax == a1, rc_index1=rc1, rc=rcx, address_repeated=ax, address_index1=a1)

    # --- verify-phrase: match writes nothing, mismatch refused ---
    d = fresh()
    open(os.path.join(d, "w"), "w").write(abandon)
    before = listing(d)
    mt = os.stat(os.path.join(d, "w")).st_mtime_ns
    rc, out, err = run(d, phrase_cmd("verify-phrase", "w", [v0["address"]]))
    row("E17-verify-match-writes-nothing", "rc 0, stdout = address, files and mtime unchanged",
        rc == 0 and out.strip() == v0["address"] and listing(d) == before
        and os.stat(os.path.join(d, "w")).st_mtime_ns == mt, rc=rc, stdout=out.strip(), files=listing(d))
    refused("E17-verify-wrong-address", "do not match the expected address", d,
            phrase_cmd("verify-phrase", "w", [v1["address"]]), secrets=secrets)
    refused("E17-verify-invalid-address", "invalid expected address", d,
            phrase_cmd("verify-phrase", "w", ["pf" + "0" * 63]), secrets=secrets)

    # --- output failures: missing dir, read-only dir, aliases, dangling symlink, partial-file rollback ---
    d = fresh()
    open(os.path.join(d, "w"), "w").write(abandon)
    refused("E18-missing-output-dir", "create temporary file", d,
            phrase_cmd("restore-phrase", "w", ["nodir/r.json", "nodir/d.json"]))
    os.mkdir(os.path.join(d, "ro"), 0o555)
    refused("E19-read-only-output-dir", "create temporary file", d,
            phrase_cmd("restore-phrase", "w", ["ro/r.json", "ro/d.json"]))
    os.mkdir(os.path.join(d, "half"))
    os.mkdir(os.path.join(d, "half-ro"), 0o555)
    refused("E20-second-output-dir-read-only", "create temporary file", d,
            phrase_cmd("restore-phrase", "w", ["half/r.json", "half-ro/d.json"]))
    refused("E21-root-equals-everyday", "create r.json", d, phrase_cmd("restore-phrase", "w", ["r.json", "r.json"]))
    os.symlink("target-not-there", os.path.join(d, "link"))
    refused("E22-dangling-symlink-output", "create link", d, phrase_cmd("restore-phrase", "w", ["link", "d.json"]))
    row("E22-symlink-target-not-created", "target-not-there absent", not os.path.exists(os.path.join(d, "target-not-there")),
        exists=os.path.exists(os.path.join(d, "target-not-there")))
    open(os.path.join(d, "d.json"), "w").write("keep")
    refused("E23-restore-day-exists-root-rolled-back", "create d.json", d,
            phrase_cmd("restore-phrase", "w", ["r.json", "d.json"]))
    d2 = fresh()
    refused("E24-create-words-equals-root", "create w", d2, phrase_cmd("create-phrase", "w", ["w", "d.json"]))
    open(os.path.join(d2, "d.json"), "w").write("keep")
    refused("E25-create-day-exists-words-and-root-rolled-back", "create d.json", d2,
            phrase_cmd("create-phrase", "w", ["r.json", "d.json"]))

    # --- input modes ---
    d = fresh()
    refused("E26-create-words-stdin", "needs a file name for the words", d,
            phrase_cmd("create-phrase", "-", ["r.json", "d.json"]))
    rc, out, err = run(d, phrase_cmd("create-phrase", "w", ["r.json", "d.json"], ["--passphrase-file", "-"]),
                       b"TREZOR\n")
    created = {n: open(os.path.join(d, n), "rb").read() for n in ("w", "r.json", "d.json")}
    modes = {n: oct(os.stat(os.path.join(d, n)).st_mode & 0o777) for n in created}
    words_new = created["w"].decode()
    row("E27-create-passphrase-stdin", "rc 0, 3 files mode 0o600, words = 24 words + newline",
        rc == 0 and set(modes.values()) == {"0o600"} and len(words_new.split()) == 24 and words_new.endswith("\n")
        and words_new.count(" ") == 23, rc=rc, address=out.strip(), modes=modes, stderr=err[:60])
    for n in ("r.json", "d.json"):
        os.unlink(os.path.join(d, n))
    open(os.path.join(d, "p"), "w").write("TREZOR\n")
    rc, out2, err = run(d, phrase_cmd("restore-phrase", "-", ["r.json", "d.json"], ["--passphrase-file", "p"]),
                        words_new.encode())
    same = {n: sha(open(os.path.join(d, n), "rb").read()) == sha(created[n]) for n in ("r.json", "d.json")}
    row("E28-create-delete-restore-words-stdin", "rc 0, same address, root+day sha256 equal to the created ones",
        rc == 0 and out2 == out and all(same.values()), rc=rc, created_address=out.strip(), restored=out2.strip(),
        root_sha=sha(created["r.json"]), day_sha=sha(created["d.json"]), equal=same)
    # Observed (finding): both from stdin is not refused up front; --passphrase-file - is read first (option
    # parsing precedes the words) and takes the whole of stdin, so the words read empty.
    d = fresh()
    refused("E29-words-and-passphrase-both-stdin", "expected 24 words, found 0", d,
            phrase_cmd("restore-phrase", "-", ["r.json", "d.json"], ["--passphrase-file", "-"]),
            stdin=(abandon + "\n").encode(), secrets=secrets)

    # --- argument refusal (help text, nothing written) ---
    d = fresh()
    open(os.path.join(d, "w"), "w").write(abandon)
    for tag, args in (("unknown-option", ["--foo", "x"]), ("option-without-value", ["--account-index"]),
                      ("extra-positional", ["extra"])):
        refused("E30-%s" % tag, "postfiat-root-account create-phrase", d,
                phrase_cmd("restore-phrase", "w", ["r.json", "d.json"], args))
    refused("E30-bad-chain-hash", "postfiat-root-account create-phrase", d,
            phrase_cmd("restore-phrase", "w", ["r.json", "d.json"]), prefix=("--chain-hash", "MD5"))
    refused("E30-empty-chain", "invalid chain domain", d, phrase_cmd("restore-phrase", "w", ["r.json", "d.json"], chain=""))

    # --- modes under umask 000 ---
    d = fresh()
    old = os.umask(0)
    rc, out, err = run(d, phrase_cmd("create-phrase", "w", ["r.json", "d.json"]))
    os.unlink(os.path.join(d, "r.json")), os.unlink(os.path.join(d, "d.json"))
    rc2, _, _ = run(d, phrase_cmd("restore-phrase", "w", ["r.json", "d.json"]))
    os.umask(old)
    modes = {n: oct(os.stat(os.path.join(d, n)).st_mode & 0o777) for n in ("w", "r.json", "d.json")}
    row("E31-modes-umask-000", "rc 0/0, words + both backups mode 0o600", rc == 0 and rc2 == 0
        and set(modes.values()) == {"0o600"}, rc=(rc, rc2), modes=modes)

    # --- HMAC key length boundary: PBKDF2 key = phrase bytes; > 128 bytes is hashed first ---
    rnd = random.Random(891)
    for n in (127, 128, 129):
        d = fresh()
        text = valid_phrase(wordlist, n, rnd)
        rc, out, err, files = address_of(d, text)
        exp = ref_entropy(text, "", 0)
        got = bytes(json.loads(files["r.json"])["entropy"]) if "r.json" in files else b""
        row("E32-phrase-%d-bytes" % n, "rc 0, entropy = reference (hashlib.pbkdf2_hmac)", rc == 0 and got == exp,
            rc=rc, phrase=text, phrase_bytes=len(text), entropy=got.hex(), reference=exp.hex())

    row("E33-no-secret-in-any-refusal", "no refusal stderr contains abandon/abandom/zebra/about/trezor/hamster",
        not leaks, leaks=leaks)
    print("EDGE rows=%d fails=%d" % (rows, fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
