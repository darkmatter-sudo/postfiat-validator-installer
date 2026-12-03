"""pytest suite for repoguard/check_repoguard.py (offline: every response comes from a fixture dict).

world() builds an all-pass fixture for two repos (one with an installer, one without); each test mutates one
response and expects exactly one FAIL/UNKNOWN row with the specified reason. The committed fixture files
(fixtures/allpass.json, fixtures/baseline.json) are checked against world() so they cannot drift."""

import copy
import hashlib
import json
import os
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
sys.path.insert(0, PKG)

import check_repoguard as rg  # noqa: E402

A = "demo/tool"  # ships install.sh
B = "demo/data"  # no installer -> G4 NA
SHA = "0123456789abcdef0123456789abcdef01234567"
INSTALL = "#!/usr/bin/env bash\necho demo installer\n"
DIGEST = hashlib.sha256(INSTALL.encode()).hexdigest()


def readme(sha=SHA, digest=DIGEST, gate=True):
    run = f'echo "{digest}  install.sh" | sha256sum -c -' + (" && sudo bash install.sh" if gate else "")
    return (
        "# demo\n\n```bash\n"
        f"curl -fsSL {rg.RAW}/{A}/main/install.sh | sudo bash\n```\n\nPinned:\n\n```bash\n"
        f"curl -fsSLo install.sh {rg.RAW}/{A}/{sha}/install.sh\n{run}\n```\n"
    )


def repo_entries(repo, installer):
    api = f"{rg.API}/repos/{repo}"
    sa = {
        "secret_scanning": {"status": "enabled"},
        "secret_scanning_push_protection": {"status": "enabled"},
    }
    d = {
        api: {"status": 200, "json": {"default_branch": "main", "security_and_analysis": sa}},
        f"{api}/rules/branches/main": {
            "status": 200,
            "json": [{"type": "deletion", "ruleset_id": 7}, {"type": "non_fast_forward", "ruleset_id": 7}],
        },
        f"{api}/rulesets/7": {"status": 200, "json": {"id": 7, "enforcement": "active", "bypass_actors": []}},
        f"{api}/vulnerability-alerts": {"status": 204, "text": ""},
    }
    if installer:
        d[f"{api}/contents/install.sh?ref=main"] = {"status": 200, "text": INSTALL}
        d[f"{api}/contents/README.md?ref=main"] = {"status": 200, "text": readme()}
        d[f"{rg.RAW}/{repo}/{SHA}/install.sh"] = {"status": 200, "text": INSTALL}
    else:
        d[f"{api}/contents/install.sh?ref=main"] = {"status": 404, "json": {"message": "Not Found"}}
    return d


def world():
    return {**repo_entries(A, True), **repo_entries(B, False)}


def baseline_world():
    """The pre-fix state seen on 2026-12-03: no rulesets, alerts off, README with only the curl-main path."""
    w = world()
    for repo in (A, B):
        api = f"{rg.API}/repos/{repo}"
        w[f"{api}/rules/branches/main"] = {"status": 200, "json": []}
        del w[f"{api}/rulesets/7"]
        w[f"{api}/vulnerability-alerts"] = {"status": 404, "json": {"message": "Vulnerability alerts are disabled."}}
    w[f"{rg.API}/repos/{A}/contents/README.md?ref=main"]["text"] = readme().split("Pinned:")[0]
    del w[f"{rg.RAW}/{A}/{SHA}/install.sh"]
    return w


def run(w):
    src = rg.Fixtures.__new__(rg.Fixtures)
    src.data = w
    rows = [r for repo in (A, B) for r in rg.check_repo(src, repo)]
    return rows, rg.summarize(rows)


def only_problem(w):
    rows, s = run(w)
    bad = [r for r in rows if r["status"] not in ("PASS", "NA")]
    assert len(bad) == 1, bad
    return bad[0], s


def test_all_pass_control():
    rows, s = run(world())
    assert [(r["repo"], r["check"], r["status"]) for r in rows] == [
        (A, "G1", "PASS"), (A, "G2", "PASS"), (A, "G3", "PASS"), (A, "G4", "PASS"),
        (B, "G1", "PASS"), (B, "G2", "PASS"), (B, "G3", "PASS"), (B, "G4", "NA"),
    ]  # fmt: skip
    assert s == {"repos": 2, "checks": 8, "pass": 7, "fail": 0, "na": 1, "unknown": 0, "open": 0}
    assert rg.exit_code(s) == 0
    assert "no install.sh on main" in rows[7]["detail"]


def test_baseline_has_five_findings():
    rows, s = run(baseline_world())
    got = sorted((r["repo"], r["check"], r["reason"]) for r in rows if r["status"] == "FAIL")
    assert got == sorted(
        [(A, "G1", "no-ruleset"), (B, "G1", "no-ruleset"), (A, "G3", "alerts-off"), (B, "G3", "alerts-off"),
         (A, "G4", "no-pinned-url")]
    )  # fmt: skip
    assert s["open"] == 5 and rg.exit_code(s) == 1


# --- G1 --------------------------------------------------------------------------------------------------------
def rules_url(repo=A):
    return f"{rg.API}/repos/{repo}/rules/branches/main"


@pytest.mark.parametrize(
    "rules,reason",
    [
        ([], "no-ruleset"),
        ([{"type": "pull_request", "ruleset_id": 7}], "no-ruleset"),
        ([{"type": "deletion", "ruleset_id": 7}], "no-non-fast-forward"),
        ([{"type": "non_fast_forward", "ruleset_id": 7}], "no-deletion"),
    ],
)
def test_g1_missing_rules(rules, reason):
    w = world()
    w[rules_url()]["json"] = rules
    bad, _ = only_problem(w)
    assert (bad["repo"], bad["check"], bad["status"], bad["reason"]) == (A, "G1", "FAIL", reason)


@pytest.mark.parametrize(
    "change,status,reason",
    [
        ({"enforcement": "evaluate"}, "FAIL", "not-active"),
        ({"bypass_actors": [{"actor_type": "RepositoryRole", "actor_id": 5}]}, "FAIL", "bypass-actors"),
        ({"bypass_actors": None}, "UNKNOWN", "bypass-not-visible"),
    ],
)
def test_g1_ruleset_details(change, status, reason):
    w = world()
    rs = w[f"{rg.API}/repos/{A}/rulesets/7"]["json"]
    for k, v in change.items():
        if v is None:
            del rs[k]
        else:
            rs[k] = v
    bad, _ = only_problem(w)
    assert (bad["check"], bad["status"], bad["reason"]) == ("G1", status, reason)


def test_g1_second_ruleset_with_bypass_is_found():
    w = world()
    w[rules_url()]["json"][1]["ruleset_id"] = 8
    w[f"{rg.API}/repos/{A}/rulesets/8"] = {"status": 200, "json": {"enforcement": "active", "bypass_actors": [{}]}}
    bad, _ = only_problem(w)
    assert (bad["reason"], bad["detail"]) == ("bypass-actors", "ruleset 8 has 1")


@pytest.mark.parametrize(
    "key,reason", [("rules", "rules-unreadable"), ("ruleset", "ruleset-unreadable"), ("repo", "repo-unreadable")]
)
def test_unreadable_is_unknown(key, reason):
    w = world()
    url = {
        "rules": rules_url(),
        "ruleset": f"{rg.API}/repos/{A}/rulesets/7",
        "repo": f"{rg.API}/repos/{A}",
    }[key]
    w[url] = {"status": 403, "json": {"message": "forbidden"}}
    rows, s = run(w)
    bad = [r for r in rows if r["status"] not in ("PASS", "NA")]
    assert {r["reason"] for r in bad} == {reason}
    assert len(bad) == (4 if key == "repo" else 1)
    assert s["unknown"] == len(bad) and rg.exit_code(s) == 3


# --- G2 --------------------------------------------------------------------------------------------------------
@pytest.mark.parametrize(
    "field,reason",
    [("secret_scanning", "secret-scanning-off"), ("secret_scanning_push_protection", "push-protection-off")],
)
def test_g2_disabled(field, reason):
    w = world()
    w[f"{rg.API}/repos/{B}"]["json"]["security_and_analysis"][field]["status"] = "disabled"
    bad, _ = only_problem(w)
    assert (bad["repo"], bad["check"], bad["status"], bad["reason"]) == (B, "G2", "FAIL", reason)


def test_g2_not_visible_anonymously():
    w = world()
    w[f"{rg.API}/repos/{B}"]["json"]["security_and_analysis"] = None
    bad, s = only_problem(w)
    assert (bad["check"], bad["status"], bad["reason"]) == ("G2", "UNKNOWN", "not-visible")
    assert rg.exit_code(s) == 3


# --- G3 --------------------------------------------------------------------------------------------------------
@pytest.mark.parametrize("code,status,reason", [(404, "FAIL", "alerts-off"), (401, "UNKNOWN", "not-visible")])
def test_g3(code, status, reason):
    w = world()
    w[f"{rg.API}/repos/{B}/vulnerability-alerts"] = {"status": code, "json": {"message": "x"}}
    bad, _ = only_problem(w)
    assert (bad["repo"], bad["check"], bad["status"], bad["reason"]) == (B, "G3", status, reason)


# --- G4 --------------------------------------------------------------------------------------------------------
def readme_url():
    return f"{rg.API}/repos/{A}/contents/README.md?ref=main"


@pytest.mark.parametrize(
    "text,reason",
    [
        (readme().split("Pinned:")[0], "no-pinned-url"),
        (readme(sha="v1.0"), "no-pinned-url"),
        (readme(sha=SHA[:12]), "no-pinned-url"),
        (readme() + readme(sha="f" * 40), "several-pins"),
        (readme().replace(DIGEST, "abc"), "no-sha256"),
        (readme() + f"\n{'e' * 64}  install.sh\n", "no-sha256"),
        (readme(gate=False), "not-gated"),
    ],
)
def test_g4_readme(text, reason):
    w = world()
    w[readme_url()]["text"] = text
    bad, _ = only_problem(w)
    assert (bad["check"], bad["status"], bad["reason"]) == ("G4", "FAIL", reason)


def test_g4_no_readme():
    w = world()
    w[readme_url()] = {"status": 404, "json": {"message": "Not Found"}}
    bad, _ = only_problem(w)
    assert bad["reason"] == "no-readme"


def test_g4_pinned_file_problems():
    pin = f"{rg.RAW}/{A}/{SHA}/install.sh"
    for entry, reason in [
        ({"status": 404, "text": "404: Not Found"}, "pin-missing"),
        ({"status": 200, "text": INSTALL + "# tampered\n"}, "hash-mismatch"),
    ]:
        w = world()
        w[pin] = entry
        bad, _ = only_problem(w)
        assert bad["reason"] == reason


def test_g4_pin_stale_when_default_branch_installer_changed():
    w = world()
    w[f"{rg.API}/repos/{A}/contents/install.sh?ref=main"]["text"] = INSTALL + "echo newer\n"
    bad, _ = only_problem(w)
    assert bad["reason"] == "pin-stale"


def test_g4_installer_unreadable():
    w = world()
    w[f"{rg.API}/repos/{A}/contents/install.sh?ref=main"] = {"status": 500, "text": ""}
    bad, s = only_problem(w)
    assert (bad["status"], bad["reason"]) == ("UNKNOWN", "installer-unreadable")


UP = "demo/upstream"
UPSHA = "89abcdef0123456789abcdef0123456789abcdef"
COMPOSE = "services: {}\n"
COMPOSE_DIGEST = hashlib.sha256(COMPOSE.encode()).hexdigest()


def fetching_installer(ref=UPSHA, digest=COMPOSE_DIGEST, check=True):
    """An install.sh that downloads a second file the way the real one does (URL built from VAR assignments)."""
    lines = [
        "#!/usr/bin/env bash",
        f"# curl -fsSL {rg.RAW}/{A}/main/install.sh | sudo bash   (comment: ignored)",
        f'REF="{ref}"',
        f'SUM="{digest}"',
        f'URL="{rg.RAW}/{UP}/${{REF}}/compose.yml"',
        'wget -q "$URL" -O compose.yml',
    ]
    if check:
        lines.append('echo "${SUM}  compose.yml" | sha256sum -c - || exit 1')
    return "\n".join(lines) + "\n"


def with_installer(text, upstream=COMPOSE):
    """world() with install.sh replaced everywhere (default branch, pinned raw file, README hash)."""
    w = world()
    digest = hashlib.sha256(text.encode()).hexdigest()
    w[f"{rg.API}/repos/{A}/contents/install.sh?ref=main"]["text"] = text
    w[f"{rg.RAW}/{A}/{SHA}/install.sh"]["text"] = text
    w[readme_url()]["text"] = readme(digest=digest)
    for ref in (UPSHA, "main"):
        w[f"{rg.RAW}/{UP}/{ref}/compose.yml"] = {"status": 200, "text": upstream}
    return w


def test_g4_installer_fetch_pinned_and_checked_passes():
    rows, s = run(with_installer(fetching_installer()))
    g4 = [r for r in rows if r["repo"] == A and r["check"] == "G4"][0]
    assert g4["status"] == "PASS" and "1 pinned+sha256 fetch" in g4["detail"] and s["open"] == 0


def test_installer_fetches_resolves_vars_and_skips_comments():
    assert rg.installer_fetches(fetching_installer()) == [(UP, UPSHA, "compose.yml")]


@pytest.mark.parametrize(
    "kwargs,upstream,reason",
    [
        ({"ref": "main"}, COMPOSE, "unpinned-fetch"),
        ({"ref": UPSHA[:12]}, COMPOSE, "unpinned-fetch"),
        ({"check": False}, COMPOSE, "fetch-unverified"),
        ({}, COMPOSE + "# changed upstream\n", "fetch-unverified"),
    ],
)
def test_g4_installer_fetch_problems(kwargs, upstream, reason):
    bad, _ = only_problem(with_installer(fetching_installer(**kwargs), upstream))
    assert (bad["check"], bad["status"], bad["reason"]) == ("G4", "FAIL", reason)


def test_g4_installer_fetch_missing():
    w = with_installer(fetching_installer())
    w[f"{rg.RAW}/{UP}/{UPSHA}/compose.yml"] = {"status": 404, "text": "404: Not Found"}
    bad, _ = only_problem(w)
    assert bad["reason"] == "fetch-missing"


def test_real_installer_fetches_are_pinned_and_hashed():
    """This repository's install.sh: every raw download is pinned to a full SHA and its sha256 is in the script."""
    with open(os.path.join(os.path.dirname(PKG), "install.sh"), encoding="utf-8") as fh:
        script = fh.read()
    fetches = rg.installer_fetches(script)
    assert fetches and all(rg.SHA40.match(ref) for _, ref, _ in fetches)
    assert "sha256sum -c" in script and rg.HEX64.search(script)


def test_g4_real_readme_is_pinned_and_gated():
    """The repository README itself must carry exactly one pinned, gated path to this repo's install.sh."""
    with open(os.path.join(os.path.dirname(PKG), "README.md"), encoding="utf-8") as fh:
        pinned, _, hashes, gated = rg.pinned_install(fh.read(), "darkmatter-sudo/postfiat-validator-installer")
    assert len(pinned) == 1 and len(hashes) == 1 and gated


# --- CLI, formats, committed fixtures --------------------------------------------------------------------------
def cli(*args):
    return subprocess.run(
        [sys.executable, "-I", os.path.join(PKG, "check_repoguard.py"), *args], capture_output=True, text=True
    )


@pytest.mark.parametrize("name,maker", [("allpass", world), ("baseline", baseline_world)])
def test_committed_fixtures_match(name, maker):
    with open(os.path.join(PKG, "fixtures", f"{name}.json"), encoding="utf-8") as fh:
        assert json.load(fh) == maker()


@pytest.mark.parametrize("name,code,open_", [("allpass", 0, 0), ("baseline", 1, 5)])
def test_cli_fixture_runs(name, code, open_):
    p = cli("--fixtures", os.path.join(PKG, "fixtures", f"{name}.json"), "--repo", A, "--repo", B, "--format", "json")
    assert p.returncode == code, p.stderr
    assert json.loads(p.stdout)["summary"]["open"] == open_


def test_cli_formats_and_summary(tmp_path):
    f = tmp_path / "w.json"
    w = copy.deepcopy(world())
    w[f"{rg.API}/repos/{A}/rulesets/7"]["json"]["bypass_actors"] = [{"actor_id": 1}]
    f.write_text(json.dumps(w))
    tsv = cli("--fixtures", str(f), "--repo", A, "--repo", B, "--format", "tsv")
    assert tsv.returncode == 1
    lines = tsv.stdout.splitlines()
    assert lines[0] == "repo\tcheck\tstatus\treason\tdetail" and len(lines) == 9
    assert f"{A}\tG1\tFAIL\tbypass-actors\truleset 7 has 1" in lines
    assert "SUMMARY mode=fixtures repos=2 checks=8 pass=6 fail=1 na=1 unknown=0 open=1" in tsv.stderr
    md = cli("--fixtures", str(f), "--repo", A, "--repo", B, "--format", "md").stdout.splitlines()
    assert md[0] == "| repo | check | status | reason | detail |" and len(md) == 10


def test_cli_missing_fixture_is_usage_error(tmp_path):
    f = tmp_path / "w.json"
    f.write_text("{}")
    p = cli("--fixtures", str(f), "--repo", A)
    assert p.returncode == 2 and "no fixture for" in p.stderr


def test_client_is_get_only():
    src = open(os.path.join(PKG, "check_repoguard.py"), encoding="utf-8").read()
    assert 'method="GET"' in src
    for verb in ("POST", "PUT", "PATCH", "DELETE"):
        assert f'method="{verb}"' not in src
