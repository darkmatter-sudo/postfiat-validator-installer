"""Tests for check_docdrift.py: a clean fixture repo, one mutation per mismatch kind, allowlist rules, exit codes."""

import importlib.util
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


# --- Shell syntax: redirections, heredocs, here-strings, separators, pipelines (base ef5f650 read `2>&1` as args) ---

SPLIT_CASES = [
    ("fd-dup", "pft-demo audit 2>&1", [["pft-demo", "audit"]]),
    ("fd-dup-before-pipe", "pft-demo 2>&1 | tee LOG", [["pft-demo"], ["tee", "LOG"]]),
    ("out", "pft-demo audit > out.txt", [["pft-demo", "audit"]]),
    ("append", "pft-demo audit >> out.txt", [["pft-demo", "audit"]]),
    ("fd-to-file", "pft-demo 2>/dev/null", [["pft-demo"]]),
    ("both", "pft-demo audit &> out.txt", [["pft-demo", "audit"]]),
    ("both-append", "pft-demo audit &>> out.txt", [["pft-demo", "audit"]]),
    ("dup-to-stderr", "pft-demo audit >&2", [["pft-demo", "audit"]]),
    ("fd-dup-1-to-2", "pft-demo audit 1>&2", [["pft-demo", "audit"]]),
    ("close-fd", "pft-demo audit 2>&-", [["pft-demo", "audit"]]),
    ("in", "pft-demo audit < in.txt", [["pft-demo", "audit"]]),
    ("fd-in", "pft-demo audit 0<in.txt", [["pft-demo", "audit"]]),
    ("read-write", "pft-demo audit <> dev.txt", [["pft-demo", "audit"]]),
    ("clobber", "pft-demo audit >| out.txt", [["pft-demo", "audit"]]),
    ("dup-in", "pft-demo audit 3<&0", [["pft-demo", "audit"]]),
    ("glued", "pft-demo audit>out.txt", [["pft-demo", "audit"]]),
    ("redir-before-args", "pft-demo >out.txt audit --json", [["pft-demo", "audit", "--json"]]),
    ("here-string-quoted", 'pft-demo audit <<< "some text"', [["pft-demo", "audit"]]),
    ("here-string-word", "pft-demo audit <<<word", [["pft-demo", "audit"]]),
    ("heredoc-head", "pft-demo audit <<EOF", [["pft-demo", "audit"]]),
    ("heredoc-head-dash-quoted", "pft-demo audit <<-'EOF'", [["pft-demo", "audit"]]),
    (
        "separators",
        "pft-demo audit 2>&1; pft-demo version >/dev/null && pft-demo apply --yes || true & wait",
        [["pft-demo", "audit"], ["pft-demo", "version"], ["pft-demo", "apply", "--yes"], ["true"], ["wait"]],
    ),
    (
        "pipeline",
        "pft-demo audit --json 2>&1 | jq .x |& tee -a LOG",
        [["pft-demo", "audit", "--json"], ["jq", ".x"], ["tee", "-a", "LOG"]],
    ),
    ("spaced-digit-is-an-argument", "pft-demo audit 2 > out.txt", [["pft-demo", "audit", "2"]]),
    ("quoted-operators-are-words", "pft-demo audit '2>&1' \"a|b\"", [["pft-demo", "audit", "2>&1", "a|b"]]),
    ("comment", "pft-demo audit   # 2>&1 | not-a-command", [["pft-demo", "audit"]]),
    ("placeholder", "sudo pft-demo audit <host> --json 2>&1", [["sudo", "pft-demo", "audit", "<host>", "--json"]]),
    (
        "stray-quote",
        "sudo pft-demo audit   the sentry's textfile",
        [["sudo", "pft-demo", "audit", "the", "sentry's", "textfile"]],
    ),
    (
        "readme-regression-diskio-238",
        "bash diskio/drill/dead-rule-fix.sh 2>&1 | tee LOG             # from a clean clone at pushed main",
        [["bash", "diskio/drill/dead-rule-fix.sh"], ["tee", "LOG"]],
    ),
]


@pytest.mark.parametrize("line,argv", [c[1:] for c in SPLIT_CASES], ids=[c[0] for c in SPLIT_CASES])
def test_split_commands(line, argv):
    assert dd.split_commands(line) == argv


# One-line redirection forms: each is still one pft-demo invocation and none is drift.
REDIR_LINES = [c[1] for c in SPLIT_CASES if c[1].startswith(("pft-demo", "sudo pft-demo")) and "<<" not in c[1]]


def test_redirection_forms_are_not_arguments(repo, capsys):
    add_fenced(repo, "demo/README.md", "\n".join(REDIR_LINES))
    rc, out = run(repo, capsys=capsys)
    assert open_findings(out) == [] and rc == 0
    # the separators line holds 3 pft-demo commands; every other line exactly one
    assert out["summary"]["invocations"] == 10 + len(REDIR_LINES) + 2


HEREDOCS = [
    ("plain", "pft-demo audit <<EOF\npft-demo bogus\nEOF"),
    ("dash-quoted-tabs", "pft-demo audit <<-'END'\n\tpft-demo bogus --nope\n\tEND"),
    ("double-quoted-into-pipe", 'cat <<"EOF" | pft-demo audit\nsystemctl start pft-nope.timer\nEOF'),
    ("two-bodies", "pft-demo audit <<A 3<<B\npft-demo bogus\nA\nNOPE_VAR=1 pft-demo audit\nB"),
]


@pytest.mark.parametrize("block", [h[1] for h in HEREDOCS], ids=[h[0] for h in HEREDOCS])
def test_heredoc_body_skipped_and_checking_resumes(repo, capsys, block):
    add_fenced(repo, "demo/README.md", block + "\npft-demo bogus-after")
    rc, out = run(repo, capsys=capsys)
    assert rc == 1 and open_findings(out) == [("unknown-subcommand", "bogus-after")]
    assert out["findings"][0]["line"] == len((repo / "demo/README.md").read_text().splitlines()) - 1


DRIFT_LINES = [
    ("sudo pft-demo 2>/dev/null bogus", ("unknown-subcommand", "bogus")),
    ("pft-demo >out.txt bogus", ("unknown-subcommand", "bogus")),
    ("pft-demo audit 2>&1 | pft-demo bogus", ("unknown-subcommand", "bogus")),
    ("cat in.txt | sudo pft-demo audit --nope 2>&1", ("unknown-flag", "--nope")),
    ("pft-demo audit <<< x; pft-demo bogus", ("unknown-subcommand", "bogus")),
    ("pft-demo audit 2>&1 && NOPE_VAR=1 pft-demo audit", ("unknown-env", "NOPE_VAR")),
    ("pft-demo audit >&2 || bash demo/missing.sh 2>&1", ("missing-script", "demo/missing.sh")),
    ("sudo pft-demo audit <host> --nope", ("unknown-flag", "--nope")),
    ("sudo pft-demo bogus   validator: copy the sentry's textfile", ("unknown-subcommand", "bogus")),
]


@pytest.mark.parametrize("line,finding", DRIFT_LINES)
def test_injected_drift_around_shell_syntax_is_found(repo, capsys, line, finding):
    add_fenced(repo, "demo/README.md", line)
    rc, out = run(repo, capsys=capsys)
    assert rc == 1 and open_findings(out) == [finding]


def test_stray_quote_line_is_checked_and_counted(repo, capsys):
    add_fenced(repo, "demo/README.md", "sudo pft-demo audit --nope   this host's textfile")
    rc, out = run(repo, capsys=capsys)
    assert rc == 1 and open_findings(out) == [("unknown-flag", "--nope")]
    assert out["summary"]["stray_quotes"] == 1 and out["stray_quotes"][0]["readme"] == "demo/README.md"


def test_table_cell_escaped_pipe_is_a_pipe(repo, capsys):
    p = repo / "demo/README.md"
    p.write_text(
        p.read_text() + "\n| step | command |\n|---|---|\n| 1 | `sudo pft-demo audit --json \\| pft-demo bogus` |\n"
    )
    rc, out = run(repo, capsys=capsys)
    assert rc == 1 and open_findings(out) == [("unknown-subcommand", "bogus")]


# --- Whole-repo corpus -----------------------------------------------------------------------------------------


def test_corpus_no_drift_and_no_line_skipped(monkeypatch, capsys):
    """Every README command line of this repository tokenizes (nothing is skipped) and the corpus has no drift."""
    monkeypatch.chdir(REPO)
    rc, out = run(".", capsys=capsys)
    assert rc == 0 and out["summary"]["open"] == 0 and out["summary"]["by_kind"]["stale-allow"] == 0
    lines = 0
    for r in [REPO / "README.md", *sorted(REPO.glob("*/README.md"))]:
        if r.parent.name in dd.SKIP_DIRS:
            continue
        text = dd.read(r)
        for _, line in dd.fenced_lines(text) + dd.inline_spans(text):
            dd.split_commands(line)  # raises nothing: no README line is dropped unparsed
            lines += 1
    assert lines > 4000


def test_corpus_injected_unknown_subcommand_is_found(monkeypatch, capsys):
    """Sensitivity on the real corpus: drift injected next to the diskio/README.md:238 regression is reported."""
    inject = (
        "\n```bash\nbash diskio/drill/dead-rule-fix.sh bogus-mode 2>&1 | tee LOG\n"
        "sudo pft-rulecheck 2>/dev/null bogus-sub | sudo pft-rulecheck check 2>&1\n```\n"
    )
    real_read = dd.read
    monkeypatch.setattr(
        dd, "read", lambda p: real_read(p) + (inject if p.as_posix().endswith("diskio/README.md") else "")
    )
    monkeypatch.chdir(REPO)
    rc, out = run(".", capsys=capsys)
    assert rc == 1
    assert sorted(open_findings(out)) == [("unknown-subcommand", "bogus-mode"), ("unknown-subcommand", "bogus-sub")]
    assert {f["readme"] for f in out["findings"] if not f["allowed"]} == {"diskio/README.md"}


# --- Mutants: reverting any one new rule must turn a test red --------------------------------------------------

MUTANTS = {
    "fd-number": [("fd = text.isdigit() and not quoted and line.startswith(REDIRS, i)", "fd = False")],
    "redirection-target": [("            target = True\n", "            target = False\n")],
    "redirection-ends-command": [('        if kind == "op":\n', '        if kind in ("op", "redir"):\n')],
    "heredoc-body": [("        body = heredoc_delims(pending[1])\n", "        body = []\n")],
    "stray-quote": [
        (
            "                word.append(c)\n                i, stray = i + 1, True\n",
            "                return [], True\n",
        )
    ],
    "table-pipe": [('span = span.replace("\\\\|", "|") if table else span', "span = span")],
    "placeholder": [
        ("        if PLACEHOLDER_RE.match(line, j):\n            return None\n", ""),
        ("            ph = PLACEHOLDER_RE.match(line, i)\n", "            ph = None\n"),
    ],
}


def scenario(mod, root, capsys):
    """Findings for a README that holds every clean form (redirections, heredocs) and every injected drift line."""
    p = root / "demo/README.md"
    p.write_text(
        p.read_text()
        + "\n```bash\n"
        + "\n".join(REDIR_LINES + [h[1] for h in HEREDOCS] + [d[0] for d in DRIFT_LINES])
        + "\n```\n\n| step | command |\n|---|---|\n| 1 | `sudo pft-demo audit --json \\| pft-demo tbl-bogus` |\n"
    )
    rc = mod.main(["--root", str(root), "--json"])
    out = json.loads(capsys.readouterr().out)
    return rc, sorted((f["line"], f["kind"], f["token"]) for f in out["findings"])


def load_mutant(tmp_path, name, edits):
    src = (HERE.parent / "check_docdrift.py").read_text()
    for old, new in edits:
        assert src.count(old) == 1, f"mutant {name}: anchor not found exactly once: {old!r}"
        src = src.replace(old, new)
    path = tmp_path / f"mutant_{name.replace('-', '_')}.py"
    path.write_text(src)
    spec = importlib.util.spec_from_file_location(path.stem, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[path.stem] = mod  # dataclasses resolve their module through sys.modules
    try:
        spec.loader.exec_module(mod)
    finally:
        del sys.modules[path.stem]
    return mod


def test_scenario_expected_on_fixed_code(repo, capsys):
    rc, got = scenario(dd, repo, capsys)
    assert rc == 1
    assert sorted({(k, t) for _, k, t in got}) == sorted(
        {f for _, f in DRIFT_LINES} | {("unknown-subcommand", "tbl-bogus")}
    )
    assert len(got) == len(DRIFT_LINES) + 1


@pytest.mark.parametrize("name", sorted(MUTANTS))
def test_reverting_each_rule_turns_red(tmp_path, capsys, name):
    good_root, bad_root = tmp_path / "good", tmp_path / "bad"
    shutil.copytree(CLEAN, good_root)
    shutil.copytree(CLEAN, bad_root)
    expected = scenario(dd, good_root, capsys)
    got = scenario(load_mutant(tmp_path, name, MUTANTS[name]), bad_root, capsys)  # a crash is a test error, not a kill
    print(
        f"MUTANT {name}: expected {len(expected[1])} findings, exit {expected[0]}; mutant {len(got[1])}, exit {got[0]}"
    )
    assert got != expected, f"mutant {name} survived"
