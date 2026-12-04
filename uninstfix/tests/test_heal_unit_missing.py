"""uninstfix upstreamwatch cases: a heal unit that is not installed is skipped without a start, without any
HEAL_STATE/HEAL_JOURNAL record and without using a rate-limit slot. Runs against the tree in $UNINSTFIX_TREE
(default: this checkout) and reuses that tree's upstreamwatch test fixtures (henv: usn-host lags 5 h; ihenv: the
imagescan ubuntu feeds lag 5 h) with its own call-recording systemctl stub that also answers `show -p LoadState`."""

import json
import os
import sys
from pathlib import Path

TREE = Path(os.environ.get("UNINSTFIX_TREE", Path(__file__).resolve().parents[2]))
sys.path.insert(0, str(TREE / "upstreamwatch" / "tests"))

import test_upstreamwatch as t
from test_upstreamwatch import env, henv, ihenv, srv  # pytest fixtures

STUB = r"""#!/usr/bin/env python3
import os, shutil, sys
a = sys.argv[1:]
with open(os.environ["SC_LOG"], "a") as f:
    f.write(" ".join(a) + "\n")
if a[:4] == ["show", "-p", "LoadState", "--value"]:
    print("not-found" if a[4] in os.environ.get("SC_MISSING", "").split() else "loaded")
    sys.exit(0)
if a[:2] == ["is-active", "--quiet"]:
    sys.exit(3)
if a[0] == "start" and a[1] in os.environ.get("SC_MISSING", "").split():
    sys.stderr.write("Failed to start " + a[1] + ": Unit " + a[1] + " not found.\n")
    sys.exit(5)
if a[0] == "start" and a[1] == "pft-imagescan-heal.service":
    src = os.environ.get("SC_IS_SRC", "")
    if src:
        shutil.copytree(os.path.join(src, "feeds"), os.path.join(os.environ["SC_IS"], "feeds"), dirs_exist_ok=True)
    sys.exit(0)
if a[0] == "start":
    src = os.environ.get("SC_HEAL_SRC", "")
    if src:
        for n in ("feed.xml.bz2", "feed.meta", "feed.etag"):
            shutil.copy(os.path.join(src, n), os.path.join(os.environ["SC_VS"], n))
    sys.exit(0)
sys.exit(64)
"""


def stub(e, missing):
    (e["tmp"] / "systemctl").write_text(STUB)
    e["env"]["SC_MISSING"] = missing


def starts(e):
    return [c for c in t.sc_calls(e) if c.startswith("start")]


def no_records(e):
    return not (e["data"] / "heal-state.json").exists() and not (e["data"] / "heal.jsonl").exists()


def test_U1_vulnscan_heal_unit_missing_is_skipped_without_records(henv):
    stub(henv, "pft-vulnscan-heal.service")
    r = t.sh(henv, "run")
    print(r.stdout)
    assert r.returncode == 0, r.stderr
    assert "heal: usn-host skip heal unit pft-vulnscan-heal.service not installed" in r.stdout
    assert starts(henv) == []
    assert no_records(henv)
    prom = (henv["tf"] / "pft_upstreamwatch_validator.prom").read_text()
    assert "pft_upstreamwatch_heal_attempts{" not in prom and 'state="local_lagging"} 1' in prom


def test_U2_imagescan_heal_unit_missing_is_skipped_without_records(ihenv):
    stub(ihenv, "pft-imagescan-heal.service")
    r = t.sh(ihenv, "run")
    print(r.stdout)
    assert r.returncode == 0, r.stderr
    assert "heal: imagescan skip heal unit pft-imagescan-heal.service not installed" in r.stdout
    assert starts(ihenv) == []
    assert no_records(ihenv)


def test_U3_no_rate_limit_slot_used_heals_after_reinstall(henv):
    stub(henv, "pft-vulnscan-heal.service")
    r = t.sh(henv, "run")
    assert "skip heal unit pft-vulnscan-heal.service not installed" in r.stdout
    henv["env"]["PFT_UW_NOW"] = str(t.NOW + 60)  # 1 min later, well inside HEAL_INTERVAL_HOURS (6 h)
    henv["env"]["SC_MISSING"] = ""  # the unit is installed again
    r = t.sh(henv, "run")
    print(r.stdout)
    assert "heal: usn-host healed" in r.stdout and "rate_limited" not in r.stdout
    assert starts(henv) == ["start pft-vulnscan-heal.service"]
    st = json.loads((henv["data"] / "heal-state.json").read_text())["usn-host"]
    assert st["attempts"] == 1 and st["last_result"] == "healed"


def test_U4_control_installed_heal_unit_still_heals(henv):
    stub(henv, "")
    r = t.sh(henv, "run")
    print(r.stdout)
    assert "heal: usn-host healed" in r.stdout
    assert starts(henv) == ["start pft-vulnscan-heal.service"]
    assert [e["event"] for e in t.journal(henv)] == ["start", "healed"]
