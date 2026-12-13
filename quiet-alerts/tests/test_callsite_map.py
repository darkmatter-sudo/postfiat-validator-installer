"""Every inventory row in quiet-alerts/script-pushers.md has at least one named test case (tests/callsite-map.tsv).

The map lists, per row, a repo-relative test file and an exact marker (a pytest function, an `ok "..."` line or an
`echo "== ..."` section header) that must occur in that file exactly once. A row without a mapped case, a map row
that is not in the inventory, a missing file or a marker that is absent or ambiguous fails.
Run: python3 -B -m pytest -q quiet-alerts/tests/test_callsite_map.py
"""

import re
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
INVENTORY = REPO / "quiet-alerts" / "script-pushers.md"
MAP = Path(__file__).with_name("callsite-map.tsv")


def inventory_rows(text):
    """Row numbers of the call-site tables: lines like '| 12 | pft-watchdog.sh:237 | ...'."""
    return {
        int(m.group(1))
        for m in re.finditer(r"^\| (\d+) \| [^|]*\.(?:sh|py):\d+", text, re.MULTILINE)
    }


def load_map(text):
    rows = []
    for n, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split("\t")
        assert len(parts) == 3, (
            f"callsite-map.tsv:{n}: want 3 tab-separated fields, got {len(parts)}"
        )
        rows.append((n, int(parts[0]), parts[1], parts[2]))
    return rows


def problems(inv_text, map_text, root=REPO):
    inv = inventory_rows(inv_text)
    out = []
    mapped = {}
    for n, row, f, marker in load_map(map_text):
        mapped.setdefault(row, []).append(n)
        if row not in inv:
            out.append(f"map line {n}: row {row} is not in the inventory")
        p = root / f
        if not p.is_file():
            out.append(f"map line {n}: {f} not found")
            continue
        c = p.read_text().count(marker)
        if c != 1:
            out.append(f"map line {n}: marker found {c} times in {f} (want 1)")
    for row in sorted(inv - set(mapped)):
        out.append(f"row {row}: no test case mapped")
    return out


def test_inventory_has_rows_1_to_23():
    assert inventory_rows(INVENTORY.read_text()) == set(range(1, 24))


def test_every_row_has_a_test_and_every_marker_resolves_once():
    assert problems(INVENTORY.read_text(), MAP.read_text()) == []


# controls: each kind of gap must be reported with its reason
def test_control_unmapped_row_is_reported():
    m = "\n".join(
        ln for ln in MAP.read_text().splitlines() if not ln.startswith("22\t")
    )
    assert problems(INVENTORY.read_text(), m) == ["row 22: no test case mapped"]


def test_control_row_not_in_inventory_is_reported():
    m = (
        MAP.read_text()
        + "24\tquiet-alerts/tests/test_callsite_map.py\tdef test_inventory_has_rows_1_to_23(\n"
    )
    assert any(
        "row 24 is not in the inventory" in p
        for p in problems(INVENTORY.read_text(), m)
    )


def test_control_missing_or_duplicate_marker_is_reported():
    m = MAP.read_text().replace(
        "def test_3_recovered_only_after_a_page(", "def test_3_renamed("
    )
    assert problems(INVENTORY.read_text(), m) == [
        f"map line {_line('3')}: marker found 0 times in quiet-alerts/tests/test_callsites_monitor.py (want 1)"
    ]
    m = MAP.read_text() + "1\tquiet-alerts/tests/test_callsites_monitor.py\t(box):\n"
    dup = [
        p
        for p in problems(INVENTORY.read_text(), m)
        if re.search(r"marker found ([2-9]|\d{2,}) times", p)
    ]
    assert len(dup) == 1, dup


def test_control_missing_file_is_reported():
    m = MAP.read_text() + "5\tquiet-alerts/tests/absent.py\tx\n"
    assert any("absent.py not found" in p for p in problems(INVENTORY.read_text(), m))


def _line(row):
    for n, line in enumerate(MAP.read_text().splitlines(), 1):
        if line.startswith(row + "\t"):
            return n
    raise AssertionError(row)
