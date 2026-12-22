"""Tests for check_docdrift.py: a clean fixture repo, one mutation per mismatch kind, allowlist rules, exit codes."""

import json
import shutil
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import check_docdrift as dd  # noqa: E402

CLEAN = HERE / "fixtures" / "clean"
REPO = HERE.parent.parent


@pytest.fixture
def repo(tmp_path):
    dst = tmp_path / "repo"
    shutil.copytree(CLEAN, dst)
    return dst


def run(root, *extra, capsys):
    rc = dd.main(["--root", str(root), "--json", *extra])
    return rc, json.loads(capsys.readouterr().out)


def add_fenced(root, rel, line):
    p = root / rel
    p.write_text(p.read_text() + f"\n```bash\n{line}\n```\n")


def open_findings(out):
    return [(f["kind"], f["token"]) for f in out["findings"] if not f["allowed"]]


def test_clean_fixture(repo, capsys):
    rc, out = run(repo, capsys=capsys)
    assert rc == 0
    assert out["findings"] == []
    assert out["summary"]["result"] == "CLEAN"
    assert out["summary"]["invocations"] == 10


@pytest.mark.parametrize(
    "line,kind,token",
    [
        ("sudo pft-demo bogus", "unknown-subcommand", "bogus"),
        ("sudo pft-demo audit --nope", "unknown-flag", "--nope"),
        ("NOPE_VAR=1 pft-demo audit", "unknown-env", "NOPE_VAR"),
        ("bash demo/missing.sh", "missing-script", "demo/missing.sh"),
        ("systemctl start pft-nope.timer", "missing-unit", "pft-nope.timer"),
        ("pft-pydemo scan --shallow", "unknown-flag", "--shallow"),
        ("pft-pydemo export", "unknown-subcommand", "export"),
        ("sudo ./install.sh --push", "unknown-flag", "--push"),
    ],
)
def test_each_mismatch_kind(repo, capsys, line, kind, token):
    # The line is appended after the fixture's yaml fence, so this also proves a skipped fence closes properly.
    add_fenced(repo, "demo/README.md", line)
    rc, out = run(repo, capsys=capsys)
    assert rc == 1
    assert open_findings(out) == [(kind, token)]
    f = out["findings"][0]
    assert f["readme"] == "demo/README.md" and f["line"] == len((repo / "demo/README.md").read_text().splitlines()) - 1


def test_env_file_block_key(repo, capsys):
    add_fenced(repo, "demo/README.md", "NOPE_KEY=1")
    rc, out = run(repo, capsys=capsys)
    assert rc == 1 and open_findings(out) == [("unknown-env", "NOPE_KEY")]


def test_suggestion(repo, capsys):
    add_fenced(repo, "demo/README.md", "sudo pft-demo audti")
    _, out = run(repo, capsys=capsys)
    assert out["findings"][0]["suggestion"] == "audit"


def test_inline_span_checked_but_paths_and_output_ignored(repo, capsys):
    p = repo / "demo/README.md"
    p.write_text(p.read_text() + "\nThen run `sudo pft-demo status`; see `demo/nothere.sh` and `A=1 B=2`.\n")
    rc, out = run(repo, capsys=capsys)
    assert rc == 1 and open_findings(out) == [("unknown-subcommand", "status")]


def test_function_argument_is_not_a_subcommand(repo, capsys):
    add_fenced(repo, "demo/README.md", "sudo pft-demo inner")
    _, out = run(repo, capsys=capsys)
    assert open_findings(out) == [("unknown-subcommand", "inner")]


def test_case_dispatch_inside_main_counts_but_helper_case_does_not():
    # pft-push style: the dispatch `case "$cmd"` sits in main(); a helper's `case "$1"` is that helper's argument.
    text = (
        'helper() {\n  case "$1" in\n    inner) : ;;\n  esac\n}\n'
        'main() {\n  local cmd="${1:-}"\n  case "$cmd" in\n    page) cmd_page ;;\n    digest|spool) : ;;\n  esac\n}\n'
        'main "$@"\n'
    )
    words = dd.shell_subcommands(text)
    assert {"page", "digest", "spool"} <= words
    assert "inner" not in words


def test_non_shell_fence_ignored(repo, capsys):
    # The fixture's yaml fence already holds "pft-demo bogus --nope"; the clean run proves it is skipped.
    assert "pft-demo bogus --nope" in (repo / "demo/README.md").read_text()
    rc, _ = run(repo, capsys=capsys)
    assert rc == 0


def test_mutation_removing_subcommand_turns_red(repo, capsys):
    """Mutation test: delete the `apply)` branch of the fixture tool -> the documented `pft-demo apply` is drift."""
    rc, _ = run(repo, capsys=capsys)
    assert rc == 0
    tool = repo / "demo/pft-demo.sh"
    src = tool.read_text()
    mutated = "\n".join(ln for ln in src.splitlines() if not ln.lstrip().startswith("apply)")) + "\n"
    assert mutated != src
    tool.write_text(mutated)
    rc, out = run(repo, capsys=capsys)
    assert rc == 1
    assert open_findings(out) == [("unknown-subcommand", "apply")]


def test_mutation_removing_python_subcommand_turns_red(repo, capsys):
    tool = repo / "pydemo/pft_pydemo.py"
    tool.write_text(tool.read_text().replace('sub.add_parser("version")', ""))
    rc, out = run(repo, capsys=capsys)
    assert rc == 1 and open_findings(out) == [("unknown-subcommand", "version")]


def test_flag_only_in_comment_is_drift(repo, capsys):
    """Usage text is documentation, not code: a flag that only appears in a comment does not count."""
    tool = repo / "demo/pft-demo.sh"
    tool.write_text(tool.read_text().replace("--json) JSON=1 ;; ", "") + "# --json\n")
    rc, out = run(repo, capsys=capsys)
    assert rc == 1 and set(open_findings(out)) == {("unknown-flag", "--json")}


def test_allowlist_hides_finding_with_reason(repo, capsys, tmp_path):
    add_fenced(repo, "demo/README.md", "systemctl stop pft-old.timer")
    allow = tmp_path / "allow.tsv"
    allow.write_text("# readme\tkind\ttoken\treason\ndemo/README.md\tmissing-unit\tpft-old.timer\texample name\n")
    rc, out = run(repo, "--allow", str(allow), capsys=capsys)
    assert rc == 0
    assert out["summary"]["allowed"] == 1 and out["findings"][0]["reason"] == "example name"


def test_default_allowlist_location(repo, capsys):
    add_fenced(repo, "demo/README.md", "systemctl stop pft-old.timer")
    (repo / "docdrift").mkdir()
    (repo / "docdrift/allow.tsv").write_text("demo/README.md\tmissing-unit\tpft-old.timer\texample name\n")
    assert run(repo, capsys=capsys)[0] == 0
    assert run(repo, "--no-allow", capsys=capsys)[0] == 1


def test_stale_allow_entry_is_drift(repo, capsys, tmp_path):
    allow = tmp_path / "allow.tsv"
    allow.write_text("demo/README.md\tunknown-flag\t--gone\tremoved in v2\n")
    rc, out = run(repo, "--allow", str(allow), capsys=capsys)
    assert rc == 1 and open_findings(out) == [("stale-allow", "--gone")]


@pytest.mark.parametrize(
    "content",
    [
        "demo/README.md\tmissing-unit\tpft-old.timer\t\n",  # empty reason
        "demo/README.md\tmissing-unit\tpft-old.timer\n",  # no reason column
        "demo/README.md\tno-such-kind\tx\twhy\n",
    ],
)
def test_bad_allowlist_is_usage_error(repo, capsys, tmp_path, content):
    allow = tmp_path / "allow.tsv"
    allow.write_text(content)
    assert dd.main(["--root", str(repo), "--allow", str(allow)]) == 2
    assert "docdrift:" in capsys.readouterr().err


@pytest.mark.parametrize(
    "args",
    [["--bogus"], ["--folder", "nosuch"], ["--allow", "/nonexistent/allow.tsv"]],
)
def test_usage_errors_exit_2(repo, args):
    assert dd.main(["--root", str(repo), *args]) == 2


def test_missing_root_is_usage_error(tmp_path):
    assert dd.main(["--root", str(tmp_path / "nope")]) == 2


def test_folder_filter(repo, capsys):
    add_fenced(repo, "demo/README.md", "sudo pft-demo bogus")
    rc, out = run(repo, "--folder", "pydemo", capsys=capsys)
    assert rc == 0 and out["summary"]["readmes"] == 1


def test_text_output(repo, capsys):
    add_fenced(repo, "demo/README.md", "sudo pft-demo audti")
    assert dd.main(["--root", str(repo)]) == 1
    out = capsys.readouterr().out
    assert "DRIFT demo/README.md:" in out and "did you mean 'audit'" in out
    assert "SUMMARY demo/README.md: open=1 allowed=0" in out
    assert out.rstrip().splitlines()[-1].startswith("RESULT DRIFT")


def test_this_repository_is_clean(monkeypatch):
    """Regression guard: the repository's own READMEs have no unexplained drift."""
    monkeypatch.chdir(REPO)  # relative root keeps local paths out of a recorded failure
    assert dd.main(["--root", "."]) == 0
