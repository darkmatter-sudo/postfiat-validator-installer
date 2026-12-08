"""Differential edge-case check for postfiatl1v2 PR #592 (node_state.json fallback in
scripts/testnet-validator-doctor).

Each case is a node_state.json body. Four readers are run on it and the node_id they
yield (or ERR) is compared with the EXPECT table, which is declared before any reader runs:
  base   = base doctor's load_json(path).get("node_id")             (the pre-PR fallback)
  head   = head doctor's load_node_state_json(path).get("node_id")  (the PR's fallback)
  cobalt = python/postfiat_rpc/cobalt.py read_node_json(path).get("node_id") at head
  rust   = port of crates/storage/src/lib.rs split_mac_trailer (L2451-2458 at head) +
           crates/storage/src/integrity.rs from_hex/hex_value (L167-187), body parsed as JSON;
           the MAC itself is not checked by any reader here (the doctor does not check it).
The doctor wraps its fallback in `except Exception: node_id = None`, so ERR in base/head
means the doctor reports node_id None for that file.
Usage: python3 -u edgecases.py <base-tree> <head-tree> <real-node_state.json>
"""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import sys
import tempfile
from pathlib import Path

H96 = "ab" * 48
NID = "validator-3"
PRETTY = '{\n  "node_id": "validator-3",\n  "status": "initialized",\n  "last_run_unix": 0\n}'
COMPACT = '{"node_id":"validator-3","status":"initialized","last_run_unix":0}'

# name -> (body, expected {reader: node_id or "ERR"}); "REAL" = the devnet file given as argv[3]
CASES = {
    "untagged_pretty": (PRETTY + "\n", dict(base=NID, head=NID, cobalt=NID, rust=NID)),
    "tagged_lf": (
        PRETTY + "\npftmac1:" + H96 + "\n",
        dict(base="ERR", head=NID, cobalt=NID, rust=NID),
    ),
    "real_devnet_node_state": (
        "REAL",
        dict(base="ERR", head="validator-0", cobalt="validator-0", rust="validator-0"),
    ),
    "tagged_no_final_newline": (
        PRETTY + "\npftmac1:" + H96,
        dict(base="ERR", head=NID, cobalt=NID, rust=NID),
    ),
    "tagged_compact_one_line_body": (
        COMPACT + "\npftmac1:" + H96 + "\n",
        dict(base="ERR", head=NID, cobalt=NID, rust=NID),
    ),
    "tagged_crlf": (
        (PRETTY + "\npftmac1:" + H96 + "\n").replace("\n", "\r\n"),
        dict(base="ERR", head=NID, cobalt="ERR", rust=NID),
    ),
    "tagged_extra_blank_lines": (
        PRETTY + "\npftmac1:" + H96 + "\n\n\n",
        dict(base="ERR", head=NID, cobalt="ERR", rust=NID),
    ),
    "tagged_uppercase_hex": (
        PRETTY + "\npftmac1:" + H96.upper() + "\n",
        dict(base="ERR", head="ERR", cobalt="ERR", rust=NID),
    ),
    "tagged_short_94_hex": (
        PRETTY + "\npftmac1:" + H96[:94] + "\n",
        dict(base="ERR", head="ERR", cobalt="ERR", rust=NID),
    ),
    "tagged_odd_95_hex": (
        PRETTY + "\npftmac1:" + H96[:95] + "\n",
        dict(base="ERR", head="ERR", cobalt="ERR", rust="ERR"),
    ),
    "tagged_long_98_hex": (
        PRETTY + "\npftmac1:" + H96 + "ab\n",
        dict(base="ERR", head="ERR", cobalt="ERR", rust=NID),
    ),
    "tagged_trailing_spaces": (
        PRETTY + "\npftmac1:" + H96 + "  \n",
        dict(base="ERR", head="ERR", cobalt="ERR", rust="ERR"),
    ),
    "trailer_only": (
        "pftmac1:" + H96 + "\n",
        dict(base="ERR", head="ERR", cobalt="ERR", rust="ERR"),
    ),
    "two_trailers": (
        PRETTY + "\npftmac1:" + H96 + "\npftmac1:" + H96 + "\n",
        dict(base="ERR", head="ERR", cobalt="ERR", rust="ERR"),
    ),
    "wrong_marker_pftmac2": (
        PRETTY + "\npftmac2:" + H96 + "\n",
        dict(base="ERR", head="ERR", cobalt="ERR", rust="ERR"),
    ),
    "body_not_object_tagged": (
        "[1, 2]\npftmac1:" + H96 + "\n",
        dict(base="ERR", head="ERR", cobalt="ERR", rust="ERR"),
    ),
    "tagged_missing_node_id": (
        '{"status": "initialized"}\npftmac1:' + H96 + "\n",
        dict(base="ERR", head=None, cobalt=None, rust=None),
    ),
    "empty_file": ("", dict(base="ERR", head="ERR", cobalt="ERR", rust="ERR")),
}


def load_doctor(tree: Path, name: str):
    loader = importlib.machinery.SourceFileLoader(
        name, str(tree / "scripts" / "testnet-validator-doctor")
    )
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


def load_cobalt(tree: Path):
    path = tree / "python" / "postfiat_rpc" / "cobalt.py"
    spec = importlib.util.spec_from_file_location("pr592_cobalt", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules["pr592_cobalt"] = module
    spec.loader.exec_module(module)
    return module


MARKER = "pftmac1:"  # integrity.rs L47 FILE_MAC_MARKER


def rust_split_mac_trailer(raw: str):
    """lib.rs L2451-2458, line by line."""
    trimmed = raw.rstrip("\n\r")  # L2452 trim_end_matches(['\n', '\r'])
    lines = trimmed.split(
        "\n"
    )  # L2453 str::lines(): split on \n, drop one trailing \r per line
    if trimmed == "":
        return None  # lines().last() is None for ""
    last_line = lines[-1].removesuffix("\r")
    if not last_line.startswith(MARKER):  # L2454 strip_prefix(FILE_MAC_MARKER)?
        return None
    tag_hex = last_line[len(MARKER) :]
    body_end = len(trimmed) - len(last_line)
    body = trimmed[:body_end].rstrip("\n\r")  # L2455-2456
    return body, tag_hex


def rust_from_hex(tag_hex: str):
    """integrity.rs L167-187: even length, ASCII, 0-9 a-f A-F."""
    if len(tag_hex) % 2 or not tag_hex.isascii():
        return None
    if any(c not in "0123456789abcdefABCDEF" for c in tag_hex):
        return None
    return bytes.fromhex(tag_hex)


def rust_reader(path: Path):
    raw = path.read_text(encoding="utf-8")
    split = rust_split_mac_trailer(raw)
    if split is None:
        body = raw  # untagged: legacy path, body used as is
    else:
        body, tag_hex = split
        if (
            rust_from_hex(tag_hex) is None
        ):  # lib.rs verify_file_body: "integrity tag ... is not valid hex"
            raise ValueError("integrity tag is not valid hex")
    value = json.loads(body)
    if not isinstance(value, dict):
        raise TypeError("not a JSON object")
    return value


def outcome(fn, path: Path):
    try:
        return fn(path).get("node_id"), ""
    except Exception as error:  # noqa: BLE001 - the doctor's fallback catches Exception too
        return "ERR", f"{type(error).__name__}: {str(error)[:70]}"


def main(argv: list[str]) -> int:
    base_tree, head_tree, real = Path(argv[0]), Path(argv[1]), Path(argv[2])
    base_doc = load_doctor(base_tree, "doctor_base")
    head_doc = load_doctor(head_tree, "doctor_head")
    cobalt = load_cobalt(head_tree)
    print("# base has load_node_state_json:", hasattr(base_doc, "load_node_state_json"))
    readers = {
        "base": base_doc.load_json,
        "head": head_doc.load_node_state_json,
        "cobalt": cobalt.read_node_json,
        "rust": rust_reader,
    }
    print("EXPECT (declared before running):")
    for name, (_, want) in CASES.items():
        print(f"  {name:30} " + " ".join(f"{r}={want[r]!r}" for r in readers))
    unexpected = 0
    with tempfile.TemporaryDirectory() as folder:
        for name, (body, want) in CASES.items():
            path = Path(folder) / f"{name}.json"
            if body == "REAL":
                path.write_bytes(real.read_bytes())
            else:
                path.write_bytes(body.encode("utf-8"))
            tail = path.read_bytes()[-24:]
            cells = []
            for reader, fn in readers.items():
                got, why = outcome(fn, path)
                ok = got == want[reader]
                unexpected += 0 if ok else 1
                cells.append(
                    f"{reader}={got!r}{'' if ok else ' UNEXPECTED(want ' + repr(want[reader]) + ')'}"
                )
                if why:
                    print(f"    {name} {reader}: {why}")
            print(
                f"CASE {name:30} bytes={path.stat().st_size} tail={tail!r} "
                + " ".join(cells)
            )
    print(f"EDGE cases={len(CASES)} readers={len(readers)} unexpected={unexpected}")
    return 1 if unexpected else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
