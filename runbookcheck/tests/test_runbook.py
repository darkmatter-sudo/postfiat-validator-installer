"""pytest suite for runbookcheck/check_runbook.py.

Synthetic git repos (tmp_path) exercise a passing and a failing case of each rule R1-R5, the GitHub slug rules,
code-fence edge cases and the allowlist; an all-layer control passes every rule; a mutation test renames one
heading in a copy of the real repository and expects exactly the findings of the alerts that link to it."""

import os
import shutil
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
REPO = os.path.dirname(PKG)
sys.path.insert(0, PKG)

import check_runbook as rb  # noqa: E402

BASE = "https://github.com/darkmatter-sudo/postfiat-validator-installer"
GOOD_MD = """# demo

## Alerts

| alert | first check |
|---|---|
| `DemoDown` | `systemctl status pft-demo.timer` |
"""


def rules(*alerts) -> str:
    """alerts: (name, url or None) -> a rules file."""
    out = ["groups:", "  - name: demo", "    rules:"]
    for name, url in alerts:
        out += [f"      - alert: {name}", "        expr: vector(1)", "        annotations:", "          summary: s"]
        if url is not None:
            out.append(f'          runbook_url: "{url}"')
    return "\n".join(out) + "\n"


def mkrepo(path, files: dict) -> str:
    root = str(path)
    for rel, text in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8") as fh:
            fh.write(text)
    subprocess.run(["git", "init", "-q", root], check=True)
    subprocess.run(["git", "-C", root, "add", "-A"], check=True)
    return root


def run(root, allow=None):
    res = rb.audit(root, allow)
    return res, {(f.rule, f.subject) for f in res.findings if not f.allowed}


def one(tmp_path, url, md=GOOD_MD, name="DemoDown"):
    root = mkrepo(tmp_path, {"alerts/demo.rules.yml": rules((name, url)), "demo/README.md": md})
    return run(root)


# --- R1-R5 pass/fail ------------------------------------------------------------------------------------------


def test_all_layer_control_passes(tmp_path):
    res, f = one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts")
    assert f == set()
    assert [res.rows[0][r] for r in rb.RULES] == ["ok"] * 5
    assert rb.summary(res)["open"] == 0 and rb.summary(res)["pass_all"] == 1


def test_r1_missing_and_empty(tmp_path):
    root = mkrepo(tmp_path, {"a.rules.yml": rules(("NoUrl", None), ("Blank", "  ")), "demo/README.md": GOOD_MD})
    res, f = run(root)
    assert f == {("R1", "NoUrl"), ("R1", "Blank")}
    assert res.rows[0]["R2"] == "-"  # later rules are not evaluated


@pytest.mark.parametrize(
    "url,why",
    [
        ("https://example.org/demo/README.md#alerts", "not a"),
        (f"{BASE}/blob/dev/demo/README.md#alerts", "not a"),
        (f"{BASE}/blob/main/demo/MISSING.md#alerts", "not a tracked"),
        (f"{BASE}/blob/main/demo/run.sh#alerts", "not a tracked"),
        (f"{BASE}/tree/main/nodir#alerts", "not a tracked"),
    ],
)
def test_r2_fail(tmp_path, url, why):
    root = mkrepo(
        tmp_path, {"alerts/demo.rules.yml": rules(("DemoDown", url)), "demo/README.md": GOOD_MD, "demo/run.sh": "x\n"}
    )
    res, f = run(root)
    assert f == {("R2", "DemoDown")}
    assert why in res.findings[0].detail


def test_r2_untracked_file_fails(tmp_path):
    root = mkrepo(tmp_path, {"alerts/demo.rules.yml": rules(("DemoDown", f"{BASE}/blob/main/x/README.md#alerts"))})
    os.makedirs(os.path.join(root, "x"))
    with open(os.path.join(root, "x/README.md"), "w") as fh:
        fh.write(GOOD_MD)  # present on disk but not in git ls-files
    assert run(root)[1] == {("R2", "DemoDown")}


def test_r2_tree_url_uses_readme(tmp_path):
    res, f = one(tmp_path, f"{BASE}/tree/main/demo#alerts")
    assert f == set() and res.rows[0]["target"] == "demo/README.md"


def test_r3_no_fragment_and_wrong_fragment(tmp_path):
    res, f = one(tmp_path, f"{BASE}/blob/main/demo/README.md")
    assert f == {("R3", "DemoDown")} and "no #anchor" in res.findings[0].detail
    res, f = one(tmp_path / "b", f"{BASE}/blob/main/demo/README.md#alert")
    assert f == {("R3", "DemoDown")} and "matches no heading" in res.findings[0].detail


def test_r3_html_anchor_counts(tmp_path):
    md = '# demo\n\n<a id="pager"></a>\nDemoDown: run `journalctl -u pft-demo.service -n 50`\n\n## Other\n'
    res, f = one(tmp_path, f"{BASE}/blob/main/demo/README.md#pager", md)
    assert f == set() and res.rows[0]["section"] == "demo/README.md:3-5"


def test_r4_section_does_not_name_alert(tmp_path):
    md = "# demo\n\n## Alerts\n\n`OtherAlert`: `systemctl status pft-demo`\n\n## Usage\n\nDemoDown is named only here\n"
    res, f = one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)
    assert f == {("R4", "DemoDown")} and "demo/README.md:3-6" in res.findings[0].detail


def test_r4_whole_word_case_sensitive(tmp_path):
    md = "# demo\n\n## Alerts\n\n- DemoDownLate: `systemctl status x.timer`\n- demodown: `systemctl status y`\n"
    assert one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)[1] == {("R4", "DemoDown")}


def test_r5_row_without_command(tmp_path):
    md = "# demo\n\n## Alerts\n\n| alert | when |\n|---|---|\n| `DemoDown` | `up == 0` for 5m |\n"
    res, f = one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)
    assert f == {("R5", "DemoDown")} and "demo/README.md:7" in res.findings[0].detail


def test_r5_command_must_be_in_the_alerts_own_entry(tmp_path):
    md = (
        "# demo\n\n## Alerts\n\n| alert | check |\n|---|---|\n| `DemoDown` | see below |\n"
        "| `OtherAlert` | `journalctl -u pft-other.service` |\n"
    )
    assert one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)[1] == {("R5", "DemoDown")}


@pytest.mark.parametrize(
    "span,ok",
    [
        ("sudo pft-demo verify", True),
        ("pft-demo --json", True),
        ("bash demo/check.sh --dry-run", True),
        ("docker logs --tail 50 postfiatd", True),
        ("$ curl -s 127.0.0.1:9100/metrics", True),
        ("pft-demo", False),  # no argument
        ("up == 0", False),
        ("for: 10m", False),
        ("server_state", False),
        ("sudo", False),
        ("rm -rf /", False),  # not a diagnosis command
    ],
)
def test_is_command(span, ok):
    assert rb.is_command(span) is ok


def test_r5_fence_after_paragraph_counts(tmp_path):
    md = (
        "# demo\n\n## Alerts\n\nDemoDown fires when the timer stops. Check it:\n\n"
        "```bash\nsystemctl status pft-demo.timer\n```\n"
    )
    assert one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)[1] == set()


def test_r5_fence_after_other_paragraph_does_not_count(tmp_path):
    md = (
        "# demo\n\n## Alerts\n\nDemoDown fires when the timer stops.\n\nOther text.\n\n"
        "```bash\nsystemctl status pft-demo.timer\n```\n"
    )
    assert one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)[1] == {("R5", "DemoDown")}


def test_r5_heading_named_section_is_the_entry(tmp_path):
    md = "# demo\n\n### DemoDown\n\nThe timer stopped.\n\n**Check:** `systemctl status pft-demo.timer`\n\n### Next\n"
    assert one(tmp_path, f"{BASE}/blob/main/demo/README.md#demodown", md)[1] == set()


def test_r5_list_item_with_continuation(tmp_path):
    md = (
        "# demo\n\n## Alerts\n\n- `DemoDown`: the timer stopped;\n"
        "  check `journalctl -u pft-demo.service -n 50`\n- `X`\n"
    )
    assert one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)[1] == set()


def test_r5_code_span_wrapped_across_lines(tmp_path):
    md = "# demo\n\n## Alerts\n\nDemoDown: run `sudo pft-demo report\n--offline /x.json` to see why.\n"
    assert one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)[1] == set()


# --- slugs and fences -----------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    "heading,slug",
    [
        ("Alerts", "alerts"),
        ("Alerts (`alerts/resources.rules.yml`)", "alerts-alertsresourcesrulesyml"),
        ("Run 1 (2026-10-26, FAIL 12/13) and what it changed", "run-1-2026-10-26-fail-1213-and-what-it-changed"),
        ("pft-slo-report", "pft-slo-report"),
        ("PFTSLOFastBurn", "pftslofastburn"),
        ("[Gap repair](#x)", "gap-repair"),
        ("**Bold** _keep_under", "bold-_keep_under"),
        ("Ünïcode & more", "ünïcode--more"),
    ],
)
def test_slug(heading, slug):
    assert rb.slugify(rb.heading_text(heading)) == slug


def test_duplicate_headings_get_suffixes():
    heads = rb.parse_headings(["# A", "## Alerts", "x", "## Alerts", "y", "## Alerts"])
    assert [h.slug for h in heads] == ["a", "alerts", "alerts-1", "alerts-2"]
    assert [(h.line, h.end) for h in heads] == [(1, 6), (2, 3), (4, 5), (6, 6)]


def test_headings_inside_fences_are_ignored():
    lines = ["# Top", "```bash", "# Alerts", "```", "~~~~", "## Alerts", "```", "~~~~", "## Real"]
    assert [h.slug for h in rb.parse_headings(lines)] == ["top", "real"]


def test_setext_headings():
    heads = rb.parse_headings(["Title", "=====", "", "Alerts", "------", "text", "", "| a |", "|---|"])
    assert [(h.level, h.slug, h.line) for h in heads] == [(1, "title", 1), (2, "alerts", 4)]


def test_fenced_anchor_does_not_resolve(tmp_path):
    md = '# demo\n\n```html\n<a id="alerts"></a>\n```\n\nDemoDown: `systemctl status x.timer`\n'
    assert one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)[1] == {("R3", "DemoDown")}


def test_code_in_fence_naming_alert_is_not_an_entry(tmp_path):
    md = "# demo\n\n## Alerts\n\n```yaml\n- alert: DemoDown\n  expr: sudo pft-demo x\n```\n"
    assert one(tmp_path, f"{BASE}/blob/main/demo/README.md#alerts", md)[1] == {("R5", "DemoDown")}


# --- allowlist ------------------------------------------------------------------------------------------------


def write(path, text):
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)
    return str(path)


def test_allow_marks_finding_and_stale_counts_open(tmp_path):
    root = mkrepo(tmp_path / "r", {"a.rules.yml": rules(("NoUrl", None)), "demo/README.md": GOOD_MD})
    allow = write(tmp_path / "allow.tsv", "NoUrl\tR1\tsynthetic heartbeat, no operator action exists\n")
    res, f = run(root, allow)
    assert f == set() and res.rows[0]["R1"] == "ALLOW" and rb.summary(res)["open"] == 0
    allow = write(tmp_path / "allow2.tsv", "NoUrl\tR2\tsynthetic heartbeat, no operator action exists\n")
    res, f = run(root, allow)
    assert f == {("R1", "NoUrl")} and len(res.stale) == 1 and rb.summary(res)["open"] == 2


@pytest.mark.parametrize(
    "row",
    [
        "NoUrl\tR1\tshort\n",
        "PFT*\tR1\tsynthetic heartbeat, no operator action exists\n",
        "NoUrl\tR9\t" + "x" * 30 + "\n",
    ],
)
def test_allow_rejects_blanket_rows(tmp_path, row):
    root = mkrepo(tmp_path / "r", {"a.rules.yml": rules(("NoUrl", None))})
    with pytest.raises(rb.UsageError):
        run(root, write(tmp_path / "allow.tsv", row))


# --- CLI ------------------------------------------------------------------------------------------------------


def test_cli_exit_codes_and_reports(tmp_path, capsys):
    root = mkrepo(tmp_path / "r", {"a.rules.yml": rules(("NoUrl", None))})
    tsv, md = str(tmp_path / "o.tsv"), str(tmp_path / "o.md")
    assert rb.main(["--root", root, "--no-allow", "--tsv", tsv, "--md", md]) == 1
    out = capsys.readouterr().out
    assert "OPEN  R1 a.rules.yml:4 NoUrl" in out and "open=1 allowed=0" in out
    assert open(tsv).read().splitlines()[1].startswith("NoUrl\ta.rules.yml:4\t")
    assert "| NoUrl | a.rules.yml:4 |" in open(md).read()
    empty = mkrepo(tmp_path / "e", {"x.md": "# x\n"})
    assert rb.main(["--root", empty, "--no-allow"]) == 2


# --- real repository ------------------------------------------------------------------------------------------


def copy_repo(dst) -> str:
    files = subprocess.run(["git", "-C", REPO, "ls-files", "-z"], check=True, capture_output=True, text=True).stdout
    for rel in filter(None, files.split("\0")):
        src = os.path.join(REPO, rel)
        if os.path.isfile(src) and not os.path.islink(src):
            os.makedirs(os.path.join(dst, os.path.dirname(rel)), exist_ok=True)
            shutil.copyfile(src, os.path.join(dst, rel))
    subprocess.run(["git", "init", "-q", str(dst)], check=True)
    subprocess.run(["git", "-C", str(dst), "add", "-A"], check=True)
    return str(dst)


@pytest.fixture(scope="module")
def real_copy(tmp_path_factory):
    return copy_repo(tmp_path_factory.mktemp("real"))


def test_real_repo_is_clean(real_copy):
    res, f = run(real_copy, os.path.join(PKG, "allow.tsv"))
    assert f == set() and res.stale == [] and len(res.alerts) >= 150


def test_real_readme_heading_mutation_flags_exactly_its_alerts(real_copy):
    readme = os.path.join(real_copy, "alerts/README.md")
    before = open(readme, encoding="utf-8").read()
    assert before.count("\n### PFTNoPeers\n") == 1
    linked = {a.name for a in rb.audit(real_copy, None).alerts if a.url.endswith("alerts/README.md#pftnopeers")}
    assert linked == {"PFTNoPeers"}
    try:
        write(readme, before.replace("\n### PFTNoPeers\n", "\n### PFTNoPeer\n", 1))  # one-line mutation
        res, f = run(real_copy, os.path.join(PKG, "allow.tsv"))
        assert f == {("R3", "PFTNoPeers")}
        assert sum(1 for x in res.findings if x.subject == "PFTNoPeers") == 1
    finally:
        write(readme, before)
    assert run(real_copy, os.path.join(PKG, "allow.tsv"))[1] == set()
