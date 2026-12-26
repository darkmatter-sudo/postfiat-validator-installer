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
    reasons = cu.load_reasons(os.path.join(root, "uninstcheck", "reasons.tsv"))
    excl = cu.load_exclusions(os.path.join(root, "uninstcheck", "installers.tsv"))
    rows = [r for r in cu.check_all(root, cu.addons(root), reasons, excl)[0] if r.cls != "NA"]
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
    assert lines[0].split("\t")[:4] == ["addon", "installer", "class", "open"]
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


# --- installer discovery (task_ae41): install-*.sh, apply/rollback tools, README-installed add-ons, NA rows ---
APPLY_SH = """#!/usr/bin/env bash
STATE_DIR=/var/lib/pft-tool
CONF=/etc/pft-tool.conf
run() { echo "+ $*"; "$@"; }
do_apply() {
  local b; b="$STATE_DIR/backup/$(date -u +%s)"
  mkdir -p "$b"
  run install -m 644 /dev/null "$CONF"
  case "$MODE" in strict) echo s ;; *) echo l ;; esac
  run install -m 644 /dev/null /etc/pft-tool.d/extra.conf
}
case "${1:-}" in
  plan) echo plan ;;
  apply)
    do_apply
    ;;
  rollback)
    rm -f "$CONF"
    cp "$STATE_DIR/orig.conf" /etc/pft-tool.d/extra.conf
    ;;
esac
"""
APPLY_MD = """# tool

## Uninstall / rollback

`pft-tool.sh rollback` removes the conf. Kept: `/var/lib/pft-tool/` (backups).
"""
README_MD = """# rdm

```bash
sudo install -m 755 rdm/pft-rdm.sh /usr/local/bin/pft-rdm
sudo install -m 644 rdm/pft-rdm.service rdm/pft-rdm.timer /etc/systemd/system/
```

## Uninstall

```bash
sudo systemctl disable --now pft-rdm.timer
sudo rm -f /usr/local/bin/pft-rdm
```
"""


def test_discovery_rules(tmp_path):
    root = write(
        tmp_path,
        {
            "a/install.sh": GOOD_SH,
            "a/pft-a.sh": APPLY_SH,  # the installed tool's apply mode: run time, not an installer
            "b/install-b.sh": NOMODE_SH,
            "b/helper.sh": "echo hi\n",
            "c/pft-tool.sh": APPLY_SH,
            "c/drill.sh": "cp /dev/null /etc/pft-drill.env\n",  # no apply arm: not an installer
            "d/README.md": README_MD,
            "d/pft-rdm.service": "",
            "d/pft-rdm.timer": "",
            "e/README.md": "# e\n\n```bash\npython3 -I e/report.py\n```\n",
            "e/report.py": "",
            "f/pft-f.sh": 'case "$1" in --apply) apply=1 ;; esac\ninstall -m 644 /dev/null /etc/pft-f.conf\n',
        },
    )
    got = {a: [(i.rel, i.kind) for i in cu.discover(root, a)] for a in cu.addons(root)}
    assert got == {
        "a": [("install.sh", "script")],
        "b": [("install-b.sh", "script")],
        "c": [("pft-tool.sh", "apply")],
        "d": [("README.md", "readme")],
        "e": [],
        "f": [],  # `--apply) apply=1 ;;` is argument parsing, not an apply branch
    }


def test_na_row_and_cli(tmp_path, capsys):
    root = write(
        tmp_path, {"e/README.md": "# e\n", "e/report.py": "", "demo/install.sh": GOOD_SH, "demo/README.md": GOOD_MD}
    )
    assert cu.main(["--root", root]) == 0
    out = capsys.readouterr().out.splitlines()
    assert "NA no-host-installer e" in out
    assert out[-1].startswith("SUMMARY addons=2 installers=1 ") and " NA=1 " in out[-1] and out[-1].endswith(" open=0")


def test_addon_without_install_sh_does_not_crash(tmp_path, capsys):
    """logship shape at a200bc8: `--addon logship` raised FileNotFoundError on the missing install.sh."""
    root = write(tmp_path, {"tool/pft-tool.sh": APPLY_SH, "tool/README.md": APPLY_MD, "docs/README.md": "# d\n"})
    assert cu.main(["--root", root, "--addon", "tool", "--addon", "docs"]) == 0
    out = capsys.readouterr().out
    assert "NA no-host-installer docs" in out and "installers=1 " in out
    assert cu.main(["--root", root, "--addon", "nosuch"]) == 2


def test_apply_rollback_classes(tmp_path):
    root = write(tmp_path, {"tool/pft-tool.sh": APPLY_SH, "tool/README.md": APPLY_MD})
    rows, rc = run(root)
    got = {r.path: (r.cls, r.src, r.line) for r in rows}
    assert got["/etc/pft-tool.conf"] == ("REMOVED", "pft-tool.sh", 8)  # through the run() wrapper
    assert got["/etc/pft-tool.d/extra.conf"][0] == "RESTORED"  # after the inline case on line 9
    assert got["/var/lib/pft-tool/backup/*"][0] == "KEPT_DOCUMENTED"  # "$STATE_DIR/backup/$(date)" -> prefix glob
    assert rc == 0
    # the same tool without its rollback arm: nothing is undone
    root2 = write(tmp_path / "x", {"tool/pft-tool.sh": APPLY_SH.split("  rollback)")[0] + "esac\n"})
    rows2, rc2 = run(root2)
    assert {r.cls for r in rows2} == {"U0", "LEFT_UNDOCUMENTED"} and rc2 == 1


def test_readme_installed_addon(tmp_path):
    root = write(tmp_path, {"rdm/README.md": README_MD, "rdm/pft-rdm.service": "", "rdm/pft-rdm.timer": ""})
    rows, rc = run(root)
    got = {r.path: (r.cls, r.line) for r in rows}
    assert got == {
        "/usr/local/bin/pft-rdm": ("REMOVED", 4),
        "/etc/systemd/system/pft-rdm.service": ("DISABLED_ONLY", 5),
        "/etc/systemd/system/pft-rdm.timer": ("DISABLED_ONLY", 5),
    }
    assert rc == 0
    # no install line for the shipped units and no Uninstall section: shipped-unit rows + U0, all open
    root2 = write(tmp_path / "x", {"rdm/README.md": "# rdm\n\nCopy the unit by hand.\n", "rdm/pft-rdm.service": ""})
    rows2, rc2 = run(root2)
    assert [(r.cls, r.path, r.note) for r in rows2] == [
        (
            "U0",
            "-",
            "no uninstall mode in README.md; README Uninstall section missing or does not say 'no uninstall mode'",
        ),
        ("LEFT_UNDOCUMENTED", "/etc/systemd/system/pft-rdm.service", "shipped unit, no install line"),
    ]
    assert rc2 == 1


def test_excluded_installer(tmp_path, capsys):
    files = {"c/pft-tool.sh": APPLY_SH, "uninstcheck/installers.tsv": "c\tpft-tool.sh\tlab-only demo tool\n"}
    root = write(tmp_path, files)
    assert cu.main(["--root", root]) == 0
    out = capsys.readouterr().out
    assert "EXCLUDED c/pft-tool.sh (reason: lab-only demo tool)" in out and " installers=0 " in out


def test_echo_functions_nested_defaults_and_quoted_fragments(tmp_path):
    sh = """#!/usr/bin/env bash
R="${PFT_T_ROOT:-}"
STATE_DIR="${STATE_DIR:-$R/var/lib/pft-t}"
CONTAINER=postfiatd
state_file() { echo "$STATE_DIR/$CONTAINER.json"; }
case "${1:-}" in
  apply)
    mkdir -p "$STATE_DIR" /etc/systemd/journald.conf.d
    echo '{}' > "$(state_file)"
    docker exec "$CONTAINER" sh -c "awk '
      {print}' $C > /etc/pfd/x.new && mv /etc/pfd/x.new /etc/pfd/x"
    ;;
  rollback) rm -rf "$STATE_DIR" ;;
esac
"""
    root = write(tmp_path, {"t/pft-t.sh": sh})
    rows, rc = run(root)
    assert sorted((r.path, r.cls) for r in rows) == [
        ("/var/lib/pft-t", "REMOVED"),  # ${STATE_DIR:-$R/var/lib/pft-t} with R empty
        ("/var/lib/pft-t/postfiatd.json", "REMOVED"),  # $(state_file) -> its echo
    ]  # no journald.conf.d (system drop-in dir), nothing from the quoted container script
    assert rc == 0


def test_scratch_home_dynamic_glob_and_out_of_tree(tmp_path):
    sh = """#!/usr/bin/env bash
BACKUP_DIR="${BACKUP_DIR:-/var/backups/pft-g}"
SNAPS=/var/lib/pft-g/snaps
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/pft-g}"
case "$1" in
  --container) CONTAINER="$2" ;;
esac
do_apply() {
  local work old ts bk sf
  work="$(mktemp -d)"; old="$work/old.cfg"
  cp /dev/null "$old"
  ts="$(date -u +%s)"; bk="$BACKUP_DIR/g-$ts.tsv"; : > "$bk"
  sf="$SNAPS/$CONTAINER.json"; : > "$sf"
  mkdir -p "$STATE_DIR"
}
case "${1:-}" in
  apply) do_apply ;;
  rollback) echo none ;;
esac
"""
    md = "# g\n\n## Uninstall\n\nRollback keeps `/var/lib/pft-g/` (snapshots).\n"
    root = write(tmp_path, {"g/pft-g.sh": sh, "g/README.md": md})
    rows, rc = run(root)
    # scratch ($work from mktemp), /var/backups and the user's state dir are not host artefacts;
    # "$SNAPS/$CONTAINER.json" with CONTAINER from an argument is the glob /var/lib/pft-g/snaps/*
    assert [(r.path, r.cls) for r in rows] == [("/var/lib/pft-g/snaps/*", "KEPT_DOCUMENTED")]
    assert rc == 0


def test_direct_target_with_dynamic_part_is_a_prefix_glob(tmp_path):
    sh = """#!/usr/bin/env bash
STATE_DIR=/var/lib/pft-d
CONTAINER="${CONTAINER:-postfiatd}"
case "$1" in --container) CONTAINER="$2" ;; esac
state_file() { echo "$STATE_DIR/$CONTAINER.json"; }
case "${2:-}" in
  apply) echo '{}' > "$(state_file)"; echo x > "$(pick_target)" ;;
  rollback) echo none ;;
esac
"""
    root = write(tmp_path, {"d/pft-d.sh": sh, "d/README.md": "# d\n\n## Uninstall\n\nKept: `/var/lib/pft-d/`.\n"})
    rows, rc = run(root)
    assert sorted((r.path, r.cls) for r in rows) == [
        ("$(pick_target)", "UNRESOLVED"),  # no literal prefix: still needs a reason
        ("/var/lib/pft-d/*", "KEPT_DOCUMENTED"),  # $(state_file) -> "$STATE_DIR/$CONTAINER.json", CONTAINER dynamic
    ]
    assert rc == 1
