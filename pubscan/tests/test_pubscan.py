"""Offline tests for pft-pubscan. Planted values are built at run time, so this file holds none of them.

PUBSCAN_MODULE (set by tests/mutate.py) points the suite at a mutated copy of pft_pubscan.py.
"""

import hashlib
import importlib.util
import io
import os
import re
import subprocess
import sys
from contextlib import redirect_stdout
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
MODULE = Path(os.environ.get("PUBSCAN_MODULE", HERE.parent / "pft_pubscan.py"))
_spec = importlib.util.spec_from_file_location("pft_pubscan_under_test", MODULE)
ps = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = ps  # dataclasses resolve string annotations through sys.modules
_spec.loader.exec_module(ps)

LINE_RE = re.compile(r"^(?P<path>\S+):(?P<line>\d+): (?P<rule>[a-z-]+) fp=[0-9a-f]{12}$")


def j(*parts, sep="."):
    return sep.join(parts)


# One planted value per rule (built from fragments). Each entry: rule -> (file text, planted value, line).
PUB_IP = j("93", "184", "216", "34")
PUB_IP6 = j("2a03", "2880", "f10c", "83", "face", "b00c", "0", "25de", sep=":")
HOST = j("fixture", "host", "07", sep="-")
USER = "fixture" + "user"
HOME_NAME = "carl" + "os"
TOPIC = j("ab12", "topic", sep="-")
TOKEN_LINE = "eyJtYW5pZmVzdCI6" + "IkZJWFRVUkUtT05MWSJ9"
SEED = ps.b58encode_check(b"\x21" + hashlib.sha256(b"pubscan-fixture-seed").digest()[:16])
OFFSET_STAMP = "2026-11-29T02:08:25" + "+01:00"


def planted():
    ph = "<redacted>"
    return {
        "public-ip": (f"line one\npeer {PUB_IP}:2559 connected\n", PUB_IP, 2),
        "host-name": (f"ok\nok\nconnected from {HOST}.example.net\n", HOST, 3),
        "user-name": (f"accepted by {USER} at 01:00Z\n", USER, 1),
        "home-path": (f"x\ncd /{'home'}/{HOME_NAME}/work\n", HOME_NAME, 2),
        "ntfy": (f"curl -d hi https://{'ntfy.sh'}/{TOPIC}\n", TOPIC, 1),
        "validator-token": (f"[server]\nport = 1\n\n[validator_token]\n{TOKEN_LINE}\n", TOKEN_LINE, 5),
        "secret-key": (f"a\nb\nc\nwallet seed {SEED}\n", SEED, 4),
        "utc-offset": (f'time="{OFFSET_STAMP}" level=warning\n', OFFSET_STAMP, 1),
        "redaction-padding": (f"  - {ph}    ok one\n  - {ph}       ok two\n", ph, 1),
    }


def bad_checksum_seed():
    last = SEED[-1]
    alt = ps.RIPPLE_ALPHABET[(ps.RIPPLE_ALPHABET.index(last) + 1) % 58]
    return SEED[:-1] + alt


CLEAN = "\n".join(
    [
        "peer 10.0.0.5:2559 and 192.0.2.7 and 127.0.0.1 and 100.64.1.1 and 2001:db8::1 and fe80::1",
        "Unpacking libonig5_6.9.7.1-2build1 and imagemagick 8:6.9.11.60+dfsg-1 (CIS 1.1.1.1-1.1.1.7, 1.1.2.1.x)",
        "clock 12:34:56 and std::string and aa:bb:cc:dd:ee:ff and a::b",
        f"near names: {HOST}0 {USER}s x{USER}",
        "/home/<name>/work /home/$USER/x /home/user/.bashrc",
        "https://ntfy.sh/<redacted> https://ntfy.sh/docs https://ntfy.sh/$NTFY_TOPIC",
        "[validator_token]",
        "<paste the token block here>",
        f"bad checksum {bad_checksum_seed()} and account rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh",
        "seed = generate_seed_from_entropy  secret: os.environ",
        "2026-11-29T02:08:25+00:00 2026-11-29T02:08:25Z 2026-11-29 13:29-14:28 window, Sun Nov 29 00:52:45 2026 +0000",
        "maintenance 2026-11-29 10:00-11:00 and 2026-11-29T22:00-01:00 and 2026-11-29 10:00:00-10:05 window",
        "[validation_seed]",
        "see the docs",
        "QUJDREVGR0hJSktMTU5PUFFSU1RVVldY",
        "  INFO  <redacted>          same pad",
        "  INFO  <redacted>          same pad",
        "",
    ]
)


@pytest.fixture
def env(tmp_path):
    mid = tmp_path / "machine-id"
    mid.write_text("0123456789abcdef0123456789abcdef\n")
    cfg = tmp_path / "pubscan.conf"
    cfg.write_text(f"[host]\nauto = no\nhostnames = {HOST}\nusernames = {USER}\n")
    return tmp_path, mid, cfg


def scanner(mid, *cfgs):
    key = ps.machine_key(str(mid))
    return ps.Scanner(ps.load_config([str(c) for c in cfgs], key, False), key)


def lines_of(text):
    return list(enumerate(text.splitlines(), start=1))


def run_main(argv):
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = ps.main(argv)
    return rc, buf.getvalue()


def test_clean_fixture_has_no_findings(env):
    _, mid, cfg = env
    found = scanner(mid, cfg).scan_lines("clean.txt", lines_of(CLEAN))
    assert found == [], [(f.rule, f.line) for f in found]


@pytest.mark.parametrize("rule", list(ps.RULES))
def test_one_planted_value_per_rule(env, rule):
    _, mid, cfg = env
    text, _value, line = planted()[rule]
    found = scanner(mid, cfg).scan_lines("p.txt", lines_of(CLEAN + text))
    base = len(CLEAN.splitlines())
    hits = [(f.rule, f.line - base) for f in found]
    want = [(rule, line)] + ([(rule, 2)] if rule == "redaction-padding" else [])
    assert hits == want


def test_every_rule_has_a_planted_fixture():
    assert set(planted()) == set(ps.RULES)


def test_ipv6_public_and_topic_literal(env):
    tmp, mid, _ = env
    cfg = tmp / "t.conf"
    cfg.write_text(f"[host]\nauto = no\ntopics = {TOPIC}\n")
    found = scanner(mid, cfg).scan_lines("x", lines_of(f"src {PUB_IP6}\nposting to {TOPIC} now\n"))
    assert [(f.rule, f.line) for f in found] == [("public-ip", 1), ("ntfy", 2)]


def test_ed25519_seed_and_tokens(env):
    _, mid, cfg = env
    ed = ps.b58encode_check(b"\x01\xe1\x4b" + bytes(range(16)))
    assert ed.startswith("sEd") and ps.is_seed(ed) and ps.is_seed(SEED) and not ps.is_seed(bad_checksum_seed())
    gh = "gh" + "p_" + "A1b2C3d4" * 5
    pem = "-----BEGIN " + "OPENSSH PRIVATE KEY-----"
    hexkey = '"master_seed_hex": "' + "0f" * 16 + '"'
    text = f"{ed}\n{gh}\n{pem}\n{hexkey}\n"
    found = scanner(mid, cfg).scan_lines("x", lines_of(text))
    assert [(f.rule, f.line) for f in found] == [("secret-key", n) for n in (1, 2, 3, 4)]


def test_offsets_and_abbrevs(env):
    _, mid, cfg = env
    cet, plus1 = "C" + "ET", "+01" + "00"
    text = f"Fri 2026-10-30 08:19:55 {cet} next\nSun Nov 29 00:52:45 2026 {plus1}\n2026-11-29 02:08:25.8 {plus1}\n"
    found = scanner(mid, cfg).scan_lines("x", lines_of(text))
    assert [(f.rule, f.line) for f in found] == [("utc-offset", n) for n in (1, 2, 3)]


def test_padding_window_separates_tables(env):
    _, mid, cfg = env
    far = "  X  <redacted>    a\n" + "filler\n" * 30 + "  X  <redacted>       b\n"
    assert scanner(mid, cfg).scan_lines("x", lines_of(far)) == []


@pytest.mark.parametrize(
    "conf, line",
    [
        (f"[allow]\nips = {j('93', '184', '216', '0')}/24\n", f"peer {PUB_IP}"),
        (f"[allow]\nvalues = sha256:{hashlib.sha256(PUB_IP.encode()).hexdigest()}\n", f"peer {PUB_IP}"),
        ("[allow-paths]\nsub/*.log = public-ip\n", f"peer {PUB_IP}"),
        (f"[allow]\nhome_users = {HOME_NAME[:3]}*\n", f"/home/{HOME_NAME}/x"),
        (f"[allow]\nntfy_topics = {TOPIC}\n", f"https://ntfy.sh/{TOPIC}"),
        ("", f"peer {PUB_IP}  # pubscan:allow=public-ip"),
        ("", f"peer {PUB_IP}  # pubscan:allow"),
    ],
)
def test_allowlist_forms(env, conf, line):
    tmp, mid, cfg = env
    allow = tmp / "allow.conf"
    allow.write_text(conf)
    if conf:  # without the allow config the same line is a finding
        assert scanner(mid, cfg).scan_lines("sub/a.log", lines_of(line)) != []
    assert scanner(mid, cfg, allow).scan_lines("sub/a.log", lines_of(line)) == []


def test_allowlist_does_not_over_allow(env):
    tmp, mid, cfg = env
    allow = tmp / "allow.conf"
    allow.write_text("[allow-paths]\nsub/*.log = ntfy\n")
    sc = scanner(mid, cfg, allow)
    assert [f.rule for f in sc.scan_lines("sub/a.log", lines_of(f"peer {PUB_IP}  # pubscan:allow=ntfy"))] == [
        "public-ip"
    ]
    assert [f.rule for f in sc.scan_lines("other/a.log", lines_of(f"https://ntfy.sh/{TOPIC}"))] == ["ntfy"]


def test_hmac_entries_and_keyed_fingerprints(env):
    tmp, mid, _ = env
    rc, out = run_main(["--machine-id", str(mid), "hash", "--lower", HOST.upper()])
    assert rc == 0 and out.startswith("hmac:") and HOST not in out
    cfg = tmp / "h.conf"
    cfg.write_text(f"[host]\nauto = no\nhostnames = {out.strip()}\n")
    f1 = scanner(mid, cfg).scan_lines("x", lines_of(f"on {HOST}"))
    assert [f.rule for f in f1] == ["host-name"]
    mid2 = tmp / "mid2"
    mid2.write_text("ffffffffffffffffffffffffffffffff\n")
    cfg2 = tmp / "plain.conf"
    cfg2.write_text(f"[host]\nauto = no\nhostnames = {HOST}\n")
    f2 = scanner(mid2, cfg2).scan_lines("x", lines_of(f"on {HOST}"))
    assert f1[0].fp != f2[0].fp
    # an hmac made with one machine-id does not match on another host
    assert scanner(mid2, cfg).scan_lines("x", lines_of(f"on {HOST}")) == []


def test_output_names_rule_file_line_only(env):
    tmp, mid, cfg = env
    d = tmp / "tree"
    d.mkdir()
    values = []
    for rule, (text, value, _line) in planted().items():
        (d / f"{rule}.txt").write_text(text)
        values.append(value)
    (d / "bin.dat").write_bytes(b"\0" + PUB_IP.encode())
    (d / ".pytest_cache").mkdir()
    (d / ".pytest_cache" / "x").write_text(PUB_IP)
    for extra in ([], ["--json"]):
        rc, out = run_main(["--machine-id", str(mid), "--config", str(cfg), *extra, "files", str(d)])
        assert rc == 1
        for v in values:
            assert v not in out, v
    rc, out = run_main(["--machine-id", str(mid), "--config", str(cfg), "--quiet", "files", str(d)])
    rows = [ln for ln in out.splitlines() if not ln.startswith("RESULT")]
    assert rows and all(LINE_RE.match(r) for r in rows), rows
    assert {LINE_RE.match(r)["rule"] for r in rows} == set(ps.RULES)
    assert "skipped: binary=1" in out and "in 9 file(s)" in out


def git(repo, *args):
    env = {**os.environ, "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z"}
    r = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, env=env, check=False)
    assert r.returncode == 0, r.stderr
    return r.stdout


@pytest.fixture
def repo(tmp_path):
    r = tmp_path / "repo"
    r.mkdir()
    git(r, "init", "-q", "-b", "main")
    git(r, "config", "user.name", "t")
    git(r, "config", "user.email", "t@example.invalid")
    git(r, "config", "core.hooksPath", "/dev/null")
    return r


def test_staged_reports_added_lines_only(env, repo):
    _, mid, cfg = env
    (repo / "a.log").write_text(f"old {PUB_IP}\nkeep\n")
    git(repo, "add", "a.log")
    git(repo, "commit", "-q", "-m", "c1")
    (repo / "a.log").write_text(f"old {PUB_IP}\nkeep\nnew clean line\n")
    git(repo, "add", "a.log")
    base = ["--machine-id", str(mid), "--config", str(cfg)]
    rc, out = run_main([*base, "staged", "--repo", str(repo)])
    assert rc == 0, out
    (repo / "b.txt").write_text(f"x\nhttps://ntfy.sh/{TOPIC}\n")
    git(repo, "add", "b.txt")
    rc, out = run_main([*base, "--quiet", "staged", "--repo", str(repo)])
    assert rc == 1 and "b.txt:2: ntfy fp=" in out and "a.log" not in out and TOPIC not in out
    git(repo, "commit", "-q", "-m", "c2")
    (repo / "a.log").write_text(f"old {PUB_IP}\nkeep\nnew clean line\nadded {PUB_IP6}\n")
    git(repo, "add", "a.log")
    rc, out = run_main([*base, "--quiet", "staged", "--repo", str(repo)])
    assert rc == 1 and out.splitlines()[0].startswith("a.log:4: public-ip fp=") and "a.log:1:" not in out


def test_tree_and_private_history(env, repo):
    _, mid, cfg = env
    (repo / "a.log").write_text(f"peer {PUB_IP}\n")
    git(repo, "add", "a.log")
    git(repo, "commit", "-q", "-m", "leak")
    (repo / "a.log").write_text("peer <redacted-ip>\n")
    git(repo, "commit", "-q", "-am", "fix")
    base = ["--machine-id", str(mid), "--config", str(cfg)]
    rc, out = run_main([*base, "tree", "--repo", str(repo)])
    assert rc == 0 and "RESULT: CLEAN" in out
    rc, out = run_main([*base, "tree", "--repo", str(repo), "--rev", "HEAD~1"])
    assert rc == 1 and "a.log:1: public-ip" in out
    rc, out = run_main([*base, "history", "--repo", str(repo)])
    assert rc == 1 and out.startswith("PRIVATE:") and "a.log" not in out and "count public-ip          1" in out
    assert "commits=2 commits_with_findings=1" in out
    rc, out = run_main([*base, "--json", "history", "--repo", str(repo)])
    assert rc == 1 and '"findings"' not in out and '"commits_with_findings": 1' in out
    rc, out = run_main([*base, "history", "--repo", str(repo), "--details"])
    assert re.search(r"^[0-9a-f]{12}:a\.log:1: public-ip fp=", out, re.MULTILINE) and PUB_IP not in out
    assert git(repo, "rev-list", "--count", "HEAD").strip() == "2"  # history untouched


def test_usage_errors(env, tmp_path):
    _, mid, cfg = env
    bad = tmp_path / "bad.conf"
    bad.write_text("[pubscan]\nrules = public-ip nosuchrule\n")
    assert run_main(["--machine-id", str(mid), "--config", str(bad), "files", str(tmp_path)])[0] == 2
    assert run_main(["--machine-id", str(tmp_path / "missing"), "files", str(tmp_path)])[0] == 2
    assert run_main(["--machine-id", str(mid), "--config", str(cfg), "files", str(tmp_path / "nope")])[0] == 2
    sel = tmp_path / "sel.conf"
    sel.write_text("[pubscan]\nrules = ntfy\n[host]\nauto = no\n")
    assert scanner(mid, sel).scan_lines("x", lines_of(f"peer {PUB_IP}")) == []
    only_host = tmp_path / "host.conf"
    only_host.write_text(f"[pubscan]\nrules = host-name\n[host]\nauto = no\nhostnames = {HOST}\nusernames = {USER}\n")
    found = scanner(mid, only_host).scan_lines("x", lines_of(f"{USER} on {HOST}"))
    assert [f.rule for f in found] == ["host-name"]
