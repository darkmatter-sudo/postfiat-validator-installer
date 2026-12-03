"""Offline tests for check_uninst.py: one fixture per class, U0, an all-pass control and the rm-deletion mutation."""

import os
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import check_uninst as cu  # noqa: E402

GOOD_SH = """#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN=/usr/local/bin/pft-demo
LIB=/usr/local/lib/pft-demo
CONF="${PFT_DEMO_CONF:-/etc/pft-demo.env}"
STATE=/var/lib/pft-demo
uninstall=false; purge=false
case "${1:-}" in --uninstall) uninstall=true ;; --purge) uninstall=true; purge=true ;; esac
put() { install -D -m "$3" "$1" "$2"; }
if $uninstall; then
  systemctl disable --now pft-demo.timer 2>/dev/null || true
  rm -f /etc/systemd/system/pft-demo.service /etc/systemd/system/pft-demo.timer
  rm -f "$BIN"
  rm -rf "$LIB"
  if $purge; then rm -rf "$STATE"; fi
  exit 0
fi
put "$HERE/pft-demo.sh" "$BIN" 755
for f in a.py b.py; do put "$HERE/$f" "$LIB/$f" 644; done
[ -f "$CONF" ] || install -m 600 /dev/null "$CONF"
install -d -m 700 "$STATE"
install -m 644 "$HERE/pft-demo.service" "$HERE/pft-demo.timer" /etc/systemd/system/
systemctl enable --now pft-demo.timer
"""
GOOD_MD = """# demo

## Uninstall

`sudo ./install.sh --uninstall` removes the script, `/usr/local/lib/pft-demo/` and both units.
Kept: `/etc/pft-demo.env` (settings) and `/var/lib/pft-demo` (history); `--purge` also deletes the state dir.
"""
NOMODE_SH = """#!/usr/bin/env bash
install -m 755 "$0" /usr/local/sbin/pft-nomode
"""
NOMODE_MD = """# nomode

### Uninstall

There is no uninstall mode: remove `/usr/local/sbin/pft-nomode` by hand.
"""


def write(root, files):
    for rel, text in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8") as fh:
            fh.write(text)
    return str(root)


def run(root, *extra):
    rows = []
    for a in cu.addons(root):
        rows += cu.check_addon(root, a, cu.load_reasons(os.path.join(root, "uninstcheck", "reasons.tsv")))
    return rows, cu.main(["--root", root, "--quiet", *extra])


def by_path(rows):
    return {(r.addon, r.path): r.cls for r in rows}


def test_allpass_control(tmp_path):
    root = write(
        tmp_path,
        {
            "demo/install.sh": GOOD_SH,
            "demo/README.md": GOOD_MD,
            "nomode/install.sh": NOMODE_SH,
            "nomode/README.md": NOMODE_MD,
        },
    )
    rows, rc = run(root)
    got = by_path(rows)
    assert rc == 0
    assert got[("demo", "/usr/local/bin/pft-demo")] == "REMOVED"
    assert got[("demo", "/usr/local/lib/pft-demo/a.py")] == "REMOVED"  # loop + helper + rm -rf parent
    assert got[("demo", "/usr/local/lib/pft-demo/b.py")] == "REMOVED"
    assert got[("demo", "/etc/systemd/system/pft-demo.timer")] == "REMOVED"
    assert got[("demo", "/etc/pft-demo.env")] == "KEPT_DOCUMENTED"  # ${VAR:-default}
    assert got[("demo", "/var/lib/pft-demo")] == "KEPT_DOCUMENTED"
    assert [r.note for r in rows if r.path == "/var/lib/pft-demo"] == ["purge removes (line 16)"]
    assert got[("nomode", "/usr/local/sbin/pft-nomode")] == "KEPT_DOCUMENTED"
    assert not any(r.cls == "U0" for r in rows)


def test_mutation_delete_one_rm_line(tmp_path):
    """Deleting the single `rm -f "$BIN"` line turns exactly one artefact into LEFT_UNDOCUMENTED."""
    mutated = GOOD_SH.replace('  rm -f "$BIN"\n', "", 1)
    assert mutated.count("\n") == GOOD_SH.count("\n") - 1
    root = write(
        tmp_path,
        {
            "demo/install.sh": mutated,
            "demo/README.md": GOOD_MD,
            "nomode/install.sh": NOMODE_SH,
            "nomode/README.md": NOMODE_MD,
        },
    )
    rows, rc = run(root)
    left = [(r.addon, r.path) for r in rows if r.cls == "LEFT_UNDOCUMENTED"]
    assert left == [("demo", "/usr/local/bin/pft-demo")]
    assert rc == 1


def test_disabled_only(tmp_path):
    sh = GOOD_SH.replace("  rm -f /etc/systemd/system/pft-demo.service /etc/systemd/system/pft-demo.timer\n", "")
    root = write(tmp_path, {"demo/install.sh": sh, "demo/README.md": GOOD_MD})
    rows, rc = run(root)
    got = by_path(rows)
    assert got[("demo", "/etc/systemd/system/pft-demo.timer")] == "DISABLED_ONLY"
    assert got[("demo", "/etc/systemd/system/pft-demo.service")] == "DISABLED_ONLY"  # via its .timer
    assert rc == 0  # DISABLED_ONLY is reported, not open


def test_left_undocumented_when_readme_silent(tmp_path):
    root = write(tmp_path, {"demo/install.sh": GOOD_SH, "demo/README.md": "# demo\n\nNo section.\n"})
    rows, rc = run(root)
    left = sorted(r.path for r in rows if r.cls == "LEFT_UNDOCUMENTED")
    assert left == ["/etc/pft-demo.env", "/var/lib/pft-demo"]
    assert rc == 1


def test_section_outside_uninstall_heading_does_not_count(tmp_path):
    md = "# demo\n\n## Files\n\n`/etc/pft-demo.env`, `/var/lib/pft-demo`\n\n## Uninstall\n\nSee above.\n"
    root = write(tmp_path, {"demo/install.sh": GOOD_SH, "demo/README.md": md})
    rows, _ = run(root)
    assert by_path(rows)[("demo", "/etc/pft-demo.env")] == "LEFT_UNDOCUMENTED"


@pytest.mark.parametrize("reason,open_", [("", 1), ("scratch copy, removed by the same run", 0)])
def test_unresolved_needs_reason(tmp_path, reason, open_):
    sh = GOOD_SH + 'dst="$(sed -n 1p /etc/pft-demo.env)"\ninstall -m 644 "$HERE/x" "$dst"\n'
    files = {"demo/install.sh": sh, "demo/README.md": GOOD_MD}
    if reason:
        files["uninstcheck/reasons.tsv"] = f"demo\t$dst\t{reason}\n"
    root = write(tmp_path, files)
    rows, rc = run(root)
    unres = [r for r in rows if r.cls == "UNRESOLVED"]
    assert [r.path for r in unres] == ["$dst"]
    assert cu.is_open(unres[0]) is bool(open_)
    assert rc == open_


def test_u0(tmp_path):
    root = write(tmp_path, {"nomode/install.sh": NOMODE_SH, "nomode/README.md": "# nomode\n\n## Uninstall\n\nTBD\n"})
    rows, rc = run(root)
    assert [r.cls for r in rows if r.cls == "U0"] == ["U0"]
    assert by_path(rows)[("nomode", "/usr/local/sbin/pft-nomode")] == "LEFT_UNDOCUMENTED"
    assert rc == 1


def test_case_arm_userdel_and_parse_arm_skipped(tmp_path):
    sh = """#!/usr/bin/env bash
role="${1:-}"
case "$role" in
--uninstall) mode=uninstall ;;
esac
case "$role" in
install)
  useradd --system pftdemo
  install -m 600 /dev/null /etc/pft-demo/key
  ssh-keygen -q -t ed25519 -N '' -f /etc/pft-demo/id_ed25519 ;;
uninstall)
  userdel pftdemo
  rm -f /etc/pft-demo/key
  [ "$purge" -eq 1 ] && rm -rf /etc/pft-demo ;;
esac
"""
    md = "# d\n\n## Uninstall\n\nKept unless `--purge`: `/etc/pft-demo/` (SSH key).\n"
    root = write(tmp_path, {"demo/install.sh": sh, "demo/README.md": md})
    rows, rc = run(root)
    got = by_path(rows)
    assert got[("demo", "user:pftdemo")] == "REMOVED"
    assert got[("demo", "/etc/pft-demo/key")] == "REMOVED"
    assert got[("demo", "/etc/pft-demo/id_ed25519")] == "KEPT_DOCUMENTED"
    assert got[("demo", "/etc/pft-demo/id_ed25519.pub")] == "KEPT_DOCUMENTED"
    assert rc == 0


def test_shared_dirs_appends_and_scratch_are_not_artefacts(tmp_path):
    sh = """#!/usr/bin/env bash
TEXTDIR=/var/lib/pft-exporter/textfile
tmp="$(mktemp)"
D="${PFT_TEST:+${PFT_DESTDIR:?}}"
units=(pft-a pft-b)
if [ "${1:-}" = --uninstall ]; then rm -f $D/etc/systemd/system/pft-a.timer; exit 0; fi
mkdir -p "$TEXTDIR"
echo x > "$tmp"
echo "line" >> /etc/pft-rulecheck.conf
for u in "${units[@]}"; do install -m 644 "$u.timer" "$D/etc/systemd/system/$u.timer"; done
"""
    root = write(tmp_path, {"demo/install.sh": sh, "demo/README.md": "# d\n"})
    rows, _ = run(root)
    assert sorted((r.path, r.cls) for r in rows) == [
        ("/etc/systemd/system/pft-a.timer", "REMOVED"),
        ("/etc/systemd/system/pft-b.timer", "LEFT_UNDOCUMENTED"),
    ]


def test_reports_and_cli_exit(tmp_path):
    root = write(tmp_path / "r", {"demo/install.sh": GOOD_SH, "demo/README.md": "# demo\n"})
    tsv, md = tmp_path / "o.tsv", tmp_path / "o.md"
    p = subprocess.run(
        [
            sys.executable,
            "-I",
            os.path.join(os.path.dirname(HERE), "check_uninst.py"),
            "--root",
            root,
            "--tsv",
            str(tsv),
            "--md",
            str(md),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert p.returncode == 1
    assert "OPEN LEFT_UNDOCUMENTED demo/install.sh:" in p.stdout
    last = p.stdout.strip().splitlines()[-1]
    assert last.startswith("SUMMARY addons=1 ") and last.endswith(" open=2")
    lines = tsv.read_text().splitlines()
    assert lines[0].split("\t")[:3] == ["addon", "class", "open"]
    assert len(lines) == 1 + len(run(root)[0])
    assert "| LEFT_UNDOCUMENTED | 2 |" in md.read_text()
    assert (
        subprocess.run(
            [
                sys.executable,
                "-I",
                os.path.join(os.path.dirname(HERE), "check_uninst.py"),
                "--root",
                str(tmp_path / "missing"),
            ],
            capture_output=True,
            check=False,
        ).returncode
        == 2
    )


def test_systemctl_through_a_variable(tmp_path):
    sh = GOOD_SH.replace("set -euo pipefail\n", 'set -euo pipefail\nSYSTEMCTL="${PFT_DEMO_SYSTEMCTL:-systemctl}"\n')
    sh = sh.replace("  systemctl disable --now", '  "$SYSTEMCTL" disable --now')
    sh = sh.replace("  rm -f /etc/systemd/system/pft-demo.service /etc/systemd/system/pft-demo.timer\n", "")
    root = write(tmp_path, {"demo/install.sh": sh, "demo/README.md": GOOD_MD})
    rows, _ = run(root)
    assert by_path(rows)[("demo", "/etc/systemd/system/pft-demo.timer")] == "DISABLED_ONLY"


def test_template_instance_disable_and_mv_rename(tmp_path):
    sh = """#!/usr/bin/env bash
CONF=/etc/pft-demo.env
pull="${2:-}"
if [ "${1:-}" = --uninstall ]; then systemctl disable --now "pft-demo-pull@$pull.timer"; exit 0; fi
sed "s/a/b/" example > "$CONF.tmp" && mv -f "$CONF.tmp" "$CONF"
install -m 644 pft-demo-pull@.service pft-demo-pull@.timer /etc/systemd/system/
"""
    root = write(tmp_path, {"demo/install.sh": sh, "demo/README.md": "# d\n"})
    got = by_path(run(root)[0])
    assert got == {
        ("demo", "/etc/pft-demo.env"): "LEFT_UNDOCUMENTED",
        ("demo", "/etc/systemd/system/pft-demo-pull@.service"): "DISABLED_ONLY",
        ("demo", "/etc/systemd/system/pft-demo-pull@.timer"): "DISABLED_ONLY",
    }
