"""Named derivation, refusal and no-partial-output mutants of PR #891 (postfiat-root-account recovery phrases).

Each mutant is (id, file, old, new, intent). `old` must occur exactly once in `file` at the PR head.
D = derivation (crates/rpc_sdk/src/root_accounts/phrase.rs), R = refusal / input handling and
P = partial output (crates/rpc_sdk/src/bin/root_account.rs), W = the wallet_wasm caller.
Usage: python3 -I mutants.py list
       python3 -I mutants.py check <tree>          (every old text occurs exactly once)
       python3 -I mutants.py apply <tree> <id>     (rewrites the file in place, prints line and change)
"""
import sys
from pathlib import Path

PH = "crates/rpc_sdk/src/root_accounts/phrase.rs"
CLI = "crates/rpc_sdk/src/bin/root_account.rs"
WASM = "crates/wallet_wasm/src/root_account_signing.rs"
MUTANTS = [
    ("D01", PH, "    words.make_ascii_lowercase();\n", "", "words not lowercased (capitals refused)"),
    ("D02", PH, "let (phrase, passphrase) = (nfkd(phrase), nfkd(passphrase));",
     "let (phrase, passphrase) = (nfkd(phrase), Zeroizing::new(passphrase.to_string()));", "passphrase not NFKD"),
    ("D03", PH, "&(account_index | HARDENED).to_be_bytes(),", "&account_index.to_be_bytes(),",
     "account index without the hardened bit"),
    ("D04", PH, "        &HARDENED.to_be_bytes(),\n    ] {", "        &0u32.to_be_bytes(),\n    ] {",
     "key index 0 instead of hardened 0"),
    ("D05", PH, "Ok((child(ROOT_ROLE), child(EVERYDAY_ROLE)))", "Ok((child(EVERYDAY_ROLE), child(ROOT_ROLE)))",
     "root and everyday roles swapped"),
    ("D06", PH, "for _ in 1..2048 {", "for _ in 1..2047 {", "2047 PBKDF2 rounds"),
    ("D07", PH, "if words.len() > key.len() {", "if words.len() >= key.len() {",
     "HMAC key of exactly 128 bytes hashed first"),
    ("D08", PH, 'hmac(&[b"mnemonic", passphrase.as_bytes()', 'hmac(&[b"mnemonic ", passphrase.as_bytes()',
     "PBKDF2 salt prefix 'mnemonic '"),
    ("D09", PH, "        chain_id.as_bytes(),\n", '        b"",\n', "chain ID left out of the HKDF info"),
    ("D10", PH, "if account_index >= HARDENED {", "if account_index > HARDENED {", "index 2^31 accepted"),
    ("D11", PH, "if passphrase.len() > MAX_PASSPHRASE_BYTES {", "if passphrase.len() >= MAX_PASSPHRASE_BYTES {",
     "4096-byte passphrase refused"),
    ("D12", PH, "let (phrase, passphrase) = (nfkd(phrase), nfkd(passphrase));\n    let words",
     ("let (phrase, passphrase) = (nfkd(phrase), nfkd(passphrase));\n"
      "    let passphrase = Zeroizing::new(passphrase.trim_end().to_string());\n    let words"),
     "trailing passphrase whitespace trimmed"),
    ("R01", CLI, "if root.address != expected {", "if false && root.address != expected {",
     "verify-phrase accepts any address"),
    ("R02", CLI, "line.contains(|c: char| c.is_control() || c == '\\u{feff}')", "line.contains(|c: char| c == '\\u{feff}')",
     "control characters accepted in the passphrase"),
    ("R03", CLI, " || c == '\\u{feff}')", ")", "byte-order mark accepted in the passphrase"),
    ("R04", CLI, "let line = line.strip_suffix('\\r').unwrap_or(line);", "let line = line;",
     "CRLF passphrase file refused"),
    ("R05", CLI, "if bytes.len() > LIMIT {", "if bytes.len() > LIMIT + 1 {", "16385-byte secret input accepted"),
    ("R06", CLI, 'format!("cannot read the words or passphrase: {e}")',
     'format!("cannot read the words or passphrase {path}: {e}")', "read error repeats the path (= the words)"),
    ("R07", CLI, 'if new && *words == "-" {', "if false {", "create-phrase accepts - for the words"),
    ("R08", CLI, "if line.is_empty() || line", "if line", "empty passphrase file accepted"),
    ("R09", CLI, '"--account-index" => account_index = number(value)?,',
     '"--account-index" => account_index = number::<u32>(value)? & 0x7fff_ffff,', "index masked to 31 bits"),
    ("P01", CLI, "            let _ = std::fs::remove_file(path);\n", "            let _ = path;\n",
     "no rollback of files already created"),
    ("P02", CLI,
     ("files.extend([(*root_path, &root_bytes[..]), (*day_path, &day_bytes[..])]);\n"
      "            create_files(&files)?;"),
     ("files.extend([(*root_path, &root_bytes[..]), (*day_path, &day_bytes[..])]);\n"
      "            for (p, b) in &files { create_file(p, b)?; }"),
     "files created one by one (no all-or-nothing)"),
    ("P03", CLI, "temp.persist_noclobber(path)", "temp.persist(path)", "existing output overwritten"),
    ("W01", WASM, "phrase::inputs(phrase, passphrase, chain, account)",
     "phrase::inputs(phrase, passphrase, chain, account.wrapping_add(1))", "wasm path derives the next account"),
    ("W02", WASM, "phrase::inputs(phrase, passphrase, chain, account)",
     "phrase::inputs(phrase, passphrase, \"postfiat-devnet-2\", account)", "wasm path ignores its chain"),
]


def main():
    cmd = sys.argv[1]
    if cmd == "list":
        for i, f, old, new, why in MUTANTS:
            print(f"MUTANT_SPEC {i} {f} {why} :: {old.strip()!r} -> {new.strip()!r}")
        return 0
    tree = Path(sys.argv[2])
    if cmd == "check":
        bad = []
        for i, f, old, _, _ in MUTANTS:
            n = (tree / f).read_text(encoding="utf-8").count(old)
            if n != 1:
                bad.append((i, n))
        for i, n in bad:
            print(f"MUTANT_STALE {i} occurs {n} times")
        print(f"MUTANT_CHECK total={len(MUTANTS)} stale={len(bad)}")
        return 1 if bad else 0
    i = sys.argv[3]
    _, f, old, new, why = next(m for m in MUTANTS if m[0] == i)
    path = tree / f
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        print(f"MUTANT_APPLY {i} FAILED: old text occurs {text.count(old)} times")
        return 1
    path.write_text(text.replace(old, new), encoding="utf-8")
    line = text[: text.index(old)].count("\n") + 1
    print(f"MUTANT_APPLY {i} {f}:L{line}: {why}")
    print(f"MUTANT_DIFF {i} - {old.strip()!r}")
    print(f"MUTANT_DIFF {i} + {new.strip()!r}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
