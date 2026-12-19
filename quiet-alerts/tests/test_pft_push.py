"""Offline tests for quiet-alerts/pft-push.sh: holds, one page per incident, RESOLVED suppression, spool, preflight.

Nothing is sent anywhere: sends go to NTFY_OUTBOX, except the send-failure cases, which point at a closed local port.
Run: python3 -B -m pytest -q quiet-alerts/tests/test_pft_push.py
"""

import os
import shutil
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent.parent / "pft-push.sh"
BASH = shutil.which("bash")
TOOLS = [
    "curl",
    "flock",
    "date",
    "mktemp",
    "tr",
    "awk",
    "sed",
    "head",
    "tail",
    "cut",
    "wc",
    "mv",
    "rm",
    "mkdir",
]
T0 = 1_800_000_000
CLOSED_PORT_ENV = "NTFY_SERVER=http://127.0.0.1:9\nNTFY_TOPIC=throwaway-test\n"


@pytest.fixture
def box(tmp_path):
    return Box(tmp_path)


class Box:
    def __init__(self, root):
        self.root = root
        self.state = root / "state"
        self.outbox = root / "outbox.tsv"
        self.context = root / "context.json"
        self.context.write_text(
            '{"hostnames": ["box-a"], "usernames": ["alice"], "secrets": []}\n'
        )

    def run(self, *args, now=T0, outbox=True, env_extra=None, path=None):
        env = {
            "PATH": path or os.environ["PATH"],
            "PFT_PUSH_STATE": str(self.state),
            "PFT_PUSH_ENV": str(self.root / "missing.env"),
            "PFT_PUSH_HOST": "testhost",
            "PFT_PUSH_NOW": str(now),
            # hermetic redaction context (never the host's /etc/pft-ntfyaudit/context.json): dummy names only
            "NTFYAUDIT_CONTEXT": str(self.context),
        }
        if outbox:
            env["NTFY_OUTBOX"] = str(self.outbox)
        env.update(env_extra or {})
        return subprocess.run(
            [BASH, str(SCRIPT), *args],
            check=False,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def page(self, key, hold=0, now=T0, **kw):
        return self.run(
            "page",
            "--key",
            key,
            "--hold",
            str(hold),
            f"DOWN {key}",
            "body",
            now=now,
            **kw,
        )

    def resolve(self, key, now=T0, **kw):
        return self.run(
            "page", "--resolve", key, f"RESOLVED {key}", "back", now=now, **kw
        )

    def sent(self):
        if not self.outbox.exists():
            return []
        return [line.split("\t") for line in self.outbox.read_text().splitlines()]

    def spool(self):
        f = self.state / "spool.tsv"
        return f.read_text().splitlines() if f.exists() else []

    def write_env(self, text):
        p = self.root / "ntfy.env"
        p.write_text(text)
        return p


def test_version(box):
    r = box.run("version")
    assert r.returncode == 0 and r.stdout.startswith("pft-push ")


def test_page_without_hold_sends_once_per_incident(box):
    r1 = box.page("node-down")
    r2 = box.page("node-down", now=T0 + 60)
    r3 = box.page("node-down", now=T0 + 3600)
    assert [r1.returncode, r2.returncode, r3.returncode] == [0, 0, 0]
    assert (
        "PAGE sent" in r1.stdout
        and "already paged" in r2.stdout
        and "already paged" in r3.stdout
    )
    assert box.sent() == [["high", "DOWN node-down", "body"]]


def test_hold_sends_only_after_hold_elapsed(box):
    outs = [box.page("k", hold=900, now=T0 + s).stdout for s in (0, 300, 600, 899)]
    assert all("held" in o for o in outs)
    assert box.sent() == []
    r = box.page("k", hold=900, now=T0 + 900)
    assert "PAGE sent after 900 s" in r.stdout
    box.page("k", hold=900, now=T0 + 1200)
    assert len(box.sent()) == 1


def test_blip_inside_hold_is_silent_and_not_spooled(box):
    box.page("blip", hold=900)
    box.page("blip", hold=900, now=T0 + 300)
    r = box.resolve("blip", now=T0 + 600)
    assert r.returncode == 0 and "blip" in r.stdout and "nothing sent" in r.stdout
    assert box.sent() == [] and box.spool() == []
    assert not (box.state / "keys" / "blip").exists()


def test_resolve_after_page_sends_resolved_and_ends_incident(box):
    box.page("k")
    r = box.resolve("k", now=T0 + 120)
    assert r.returncode == 0 and "RESOLVED sent" in r.stdout
    assert box.sent() == [["high", "DOWN k", "body"], ["default", "RESOLVED k", "back"]]
    assert not (box.state / "keys" / "k").exists()
    box.page("k", now=T0 + 200)  # a new incident pages again
    assert len(box.sent()) == 3


def test_resolve_without_incident_sends_nothing(box):
    r = box.resolve("never")
    assert r.returncode == 0 and "no active incident" in r.stdout
    assert box.sent() == []


def test_resolve_twice_sends_one_resolved(box):
    box.page("k")
    box.resolve("k", now=T0 + 60)
    box.resolve("k", now=T0 + 120)
    assert [s[1] for s in box.sent()] == ["DOWN k", "RESOLVED k"]


def test_gap_restarts_an_unpaged_incident(box):
    box.page("k", hold=900)
    r = box.page(
        "k", hold=900, now=T0 + 2000
    )  # > default gap 1800 s since the last call
    assert "new incident" in r.stdout and "held (0 s" in r.stdout
    box.page("k", hold=900, now=T0 + 2899)
    assert box.sent() == []
    box.page("k", hold=900, now=T0 + 2900)
    assert len(box.sent()) == 1


def test_gap_does_not_reset_a_paged_incident(box):
    box.page("k")
    r = box.page("k", now=T0 + 99999)
    assert "already paged" in r.stdout and len(box.sent()) == 1


def test_keys_are_independent(box):
    box.page("a", hold=900)
    box.page("b")
    assert [s[1] for s in box.sent()] == ["DOWN b"]


def test_page_send_failure_keeps_incident_unpaged_and_retries(box):
    env = box.write_env(CLOSED_PORT_ENV)
    r = box.page("k", outbox=False, env_extra={"PFT_PUSH_ENV": str(env)})
    assert r.returncode == 1 and "send failed" in r.stderr
    assert "paged=0" in (box.state / "keys" / "k").read_text()
    r2 = box.page("k", now=T0 + 60)
    assert r2.returncode == 0 and "PAGE sent after 60 s" in r2.stdout
    assert len(box.sent()) == 1


def test_resolve_send_failure_keeps_paged_state_and_retries(box):
    box.page("k")
    env = box.write_env(CLOSED_PORT_ENV)
    r = box.resolve(
        "k", now=T0 + 60, outbox=False, env_extra={"PFT_PUSH_ENV": str(env)}
    )
    assert r.returncode == 1
    assert "paged=1" in (box.state / "keys" / "k").read_text()
    r2 = box.resolve("k", now=T0 + 120)
    assert r2.returncode == 0 and [s[1] for s in box.sent()] == ["DOWN k", "RESOLVED k"]


@pytest.mark.parametrize(
    "text",
    ["", "NTFY_SERVER=http://127.0.0.1:9\n", "NTFY_TOPIC=t\n"],
    ids=["empty", "no-topic", "no-server"],
)
def test_incomplete_env_is_config_error(box, text):
    env = box.write_env(text)
    r = box.page("k", outbox=False, env_extra={"PFT_PUSH_ENV": str(env)})
    assert r.returncode == 2 and "not set" in r.stderr


def test_missing_env_is_config_error(box):
    r = box.page("k", outbox=False)
    assert r.returncode == 2 and "not readable" in r.stderr
    assert "paged=0" in (box.state / "keys" / "k").read_text()


def test_env_file_is_parsed_not_sourced(box):
    marker = box.root / "pwned"
    env = box.write_env(
        f"NTFY_SERVER=http://127.0.0.1:9\nNTFY_TOPIC=$(touch {marker})\ntouch {marker}\n"
    )
    r = box.page("k", outbox=False, env_extra={"PFT_PUSH_ENV": str(env)})
    assert r.returncode == 1 and not marker.exists()


def test_env_option_overrides_variable(box):
    env = box.write_env(CLOSED_PORT_ENV)
    r = box.run("page", "--key", "k", "--env", str(env), "T", "M", outbox=False)
    assert r.returncode == 1 and "send failed" in r.stderr


def test_deliver_sends_now_low_without_key_or_spool(box):
    r = box.run("deliver", "Daily digest 2027-01-15", "line1\nline2")
    r2 = box.run("deliver", "Daily digest 2027-01-16", "x", now=T0 + 86400)
    assert r.returncode == 0 and "deliver: sent" in r.stdout and r2.returncode == 0
    assert box.sent() == [
        ["low", "Daily digest 2027-01-15", "line1 line2"],
        ["low", "Daily digest 2027-01-16", "x"],
    ]
    assert box.spool() == [] and not any((box.state / "keys").glob("*"))


def test_deliver_priority_option(box):
    r = box.run("deliver", "--priority", "default", "T", "M")
    assert r.returncode == 0 and box.sent() == [["default", "T", "M"]]


def test_deliver_send_failure_exits_1(box):
    env = box.write_env(CLOSED_PORT_ENV)
    r = box.run("deliver", "--env", str(env), "T", "M", outbox=False)
    assert r.returncode == 1 and "deliver: send failed" in r.stderr


def test_deliver_missing_env_is_config_error(box):
    r = box.run("deliver", "T", "M", outbox=False)
    assert r.returncode == 2 and "not readable" in r.stderr


def test_digest_spools_without_sending(box):
    r = box.run("digest", "--source", "pft-maint", "window\tstart", "line1\nline2\tx")
    assert r.returncode == 0 and "nothing sent" in r.stdout
    assert box.sent() == []
    assert box.spool() == [f"{T0}\ttesthost\tpft-maint\twindow start\tline1 line2 x"]


def test_digest_message_is_capped(box):
    box.run("digest", "--source", "s", "t", "x" * 5000)
    assert len(box.spool()[0].split("\t")[4]) == 600


def test_spool_cap_drops_oldest(box):
    for i in range(5):
        box.run(
            "digest",
            "--source",
            "s",
            f"t{i}",
            "m",
            now=T0 + i,
            env_extra={"PFT_PUSH_SPOOL_MAX": "3"},
        )
    assert [line.split("\t")[3] for line in box.spool()] == ["t2", "t3", "t4"]


def test_spool_show_and_trim_by_time(box):
    for i in range(4):
        box.run("digest", "--source", "s", f"t{i}", "m", now=T0 + 100 * i)
    r = box.run("spool", "show", "--until", str(T0 + 150))
    assert r.returncode == 0 and [x.split("\t")[3] for x in r.stdout.splitlines()] == [
        "t0",
        "t1",
    ]
    r = box.run("spool", "show", now=T0 + 1000)
    assert len(r.stdout.splitlines()) == 4
    r = box.run("spool", "trim", "--until", str(T0 + 150))
    assert (
        r.returncode == 0 and "removed 2 line(s)" in r.stdout and "kept 2" in r.stdout
    )
    assert [x.split("\t")[3] for x in box.spool()] == ["t2", "t3"]


def test_spool_empty(box):
    r = box.run("spool", "show")
    assert r.returncode == 0 and r.stdout == ""
    r = box.run("spool", "trim", "--until", str(T0))
    assert r.returncode == 0 and "spool empty" in r.stdout


def test_spool_malformed_lines_skipped_and_trimmed(box):
    box.run("digest", "--source", "s", "good", "m")
    with open(box.state / "spool.tsv", "a") as f:
        f.write("garbage line\nNaN\tx\ty\tz\tw\n")
    r = box.run("spool", "show")
    assert r.returncode == 0 and len(r.stdout.splitlines()) == 1
    assert "2 malformed line(s) skipped" in r.stderr
    box.run("spool", "trim", "--until", str(T0 - 1))
    assert len(box.spool()) == 1


def test_spool_trim_needs_until(box):
    assert box.run("spool", "trim").returncode == 2
    assert box.run("spool", "show", "--until", "soon").returncode == 2


def test_parallel_digest_appends_are_not_lost(box):
    box.run("version")
    with ThreadPoolExecutor(10) as ex:
        rs = list(
            ex.map(
                lambda i: box.run("digest", "--source", "s", f"t{i}", "m"), range(20)
            )
        )
    assert all(r.returncode == 0 for r in rs)
    assert len(box.spool()) == 20


def test_corrupt_key_state_starts_new_incident(box):
    (box.state / "keys").mkdir(parents=True)
    (box.state / "keys" / "k").write_text("first=abc last= paged=1\n")
    r = box.page("k", hold=900, now=T0)
    assert "corrupt state" in r.stderr and "held (0 s" in r.stdout and box.sent() == []


def test_status_lists_keys_and_spool(box):
    box.page("a", hold=900)
    box.run("digest", "--source", "s", "t", "m")
    r = box.run("status", now=T0 + 30)
    assert (
        "key a age=30s last=30s paged=0" in r.stdout
        and "active keys: 1" in r.stdout
        and "spool lines: 1" in r.stdout
    )


@pytest.mark.parametrize(
    "args",
    [
        ["page", "--key", "../etc", "T", "M"],
        ["page", "--key", "a/b", "T", "M"],
        ["page", "--key", "", "T", "M"],
        ["page", "T", "M"],
        ["page", "--key", "k", "--resolve", "k", "T", "M"],
        ["page", "--key", "k", "--hold", "15m", "T", "M"],
        ["page", "--key", "k", "--priority", "loud", "T", "M"],
        ["page", "--key", "k", "T"],
        ["page", "--key", "k", "--bogus", "T", "M"],
        ["digest", "T", "M"],
        ["digest", "--source", "s", "T"],
        ["deliver", "T"],
        ["deliver", "--priority", "loud", "T", "M"],
        ["deliver", "--bogus", "T", "M"],
        ["nope"],
        [],
    ],
    ids=lambda a: " ".join(a) or "no-args",
)
def test_usage_errors_exit_2_and_do_nothing(box, args):
    r = box.run(*args)
    assert r.returncode == 2
    assert box.sent() == [] and box.spool() == []
    assert not (box.state / "keys").exists() or not any((box.state / "keys").iterdir())


@pytest.mark.parametrize("missing", TOOLS)
def test_preflight_missing_tool_exits_2(box, missing):
    bindir = box.root / "bin"
    bindir.mkdir()
    for t in TOOLS:
        if t != missing:
            (bindir / t).symlink_to(shutil.which(t))
    r = box.page("k", path=str(bindir))
    assert r.returncode == 2 and f"missing tool: {missing}" in r.stderr
    assert box.sent() == [] and not box.state.exists()


def test_preflight_control_all_tools_present(box):
    bindir = box.root / "bin"
    bindir.mkdir()
    for t in TOOLS:
        (bindir / t).symlink_to(shutil.which(t))
    r = box.page("k", path=str(bindir))
    assert r.returncode == 0 and len(box.sent()) == 1


def test_script_lists_the_same_tools_as_the_test():
    line = next(x for x in SCRIPT.read_text().splitlines() if x.startswith("TOOLS="))
    assert line.split("=", 1)[1].strip('"').split() == TOOLS


# ---- central redaction (../ntfyaudit): every title/message passes the redactor before it leaves, fail closed ----

SENSITIVE_TITLE = "[validator] PFTNodeDown critical on box-a"
SENSITIVE_MSG = (
    "peer 203.0.113.7 dropped; log /home/alice/run.log; "
    "container 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef; token tk_abcdefghijklmnopqrstuvwxyz123"  # pubscan:allow=secret-key (synthetic fixture, no real value)
)


def test_page_payload_is_redacted_and_keeps_the_actionable_parts(box):
    r = box.run("page", "--key", "k1", SENSITIVE_TITLE, SENSITIVE_MSG)
    assert r.returncode == 0, r.stderr
    ((prio, title, msg),) = box.sent()
    assert prio == "high"
    assert title == "[validator] PFTNodeDown critical on <redacted:hostname>"
    for raw in (
        "203.0.113.7",
        "/home/alice",
        "0123456789abcdef" * 4,
        "tk_abcdef",
        "box-a",
    ):
        assert raw not in title + msg
    for cls in ("ipv4-public", "home-path", "container-id", "token"):
        assert f"<redacted:{cls}>" in msg


def test_deliver_and_resolve_are_redacted_too(box):
    assert box.run("page", "--key", "k2", "t", "m").returncode == 0
    assert (
        box.run(
            "page", "--resolve", "k2", "RECOVERED box-a", "was 203.0.113.9"
        ).returncode
        == 0
    )
    assert (
        box.run(
            "deliver", "Daily digest", "alice logged in from 203.0.113.10"
        ).returncode
        == 0
    )
    rows = box.sent()
    assert rows[1][1:] == [
        "RECOVERED <redacted:hostname>",
        "was <redacted:ipv4-public>",
    ]
    assert rows[2][1:] == [
        "Daily digest",
        "<redacted:username> logged in from <redacted:ipv4-public>",
    ]


def test_own_topic_and_token_are_secrets(box):
    env = box.root / "ntfy.env"
    env.write_text(
        "NTFY_SERVER=http://127.0.0.1:9\nNTFY_TOPIC=topic-x1y2z3\nNTFY_TOKEN=tok-q9w8e7\n"
    )
    r = box.run(
        "page",
        "--key",
        "k3",
        "t",
        "sub topic-x1y2z3 with tok-q9w8e7",
        env_extra={"PFT_PUSH_ENV": str(env)},
    )
    assert r.returncode == 0, r.stderr
    assert box.sent()[0][2] == "sub <redacted:token> with <redacted:token>"


def test_clean_payload_passes_unchanged(box):
    title, msg = (
        "[sentry] PFTDiskFull warning",
        "disk 91% on sentry (severity warning): free space now",
    )
    assert box.run("page", "--key", "k4", title, msg).returncode == 0
    assert box.sent() == [["high", title, msg]]


@pytest.mark.parametrize(
    "redactor",
    ["missing", "failing", "bad-context"],
    ids=["missing", "failing", "bad-context"],
)
def test_redactor_failure_withholds_text_but_still_pages(box, redactor):
    extra = {}
    if redactor == "missing":
        extra["PFT_REDACT_BIN"] = str(box.root / "no-such-redactor")
    elif redactor == "failing":
        bad = box.root / "bad-redactor"
        bad.write_text("#!/bin/sh\ncat >/dev/null\necho boom >&2\nexit 2\n")
        bad.chmod(0o755)
        extra["PFT_REDACT_BIN"] = str(bad)
    else:
        box.context.write_text("not json\n")
    r = box.run("page", "--key", "k5", SENSITIVE_TITLE, SENSITIVE_MSG, env_extra=extra)
    assert r.returncode == 0, r.stderr
    assert box.sent() == [
        [
            "high",
            "[title withheld: redactor unavailable]",
            "[message withheld: redactor unavailable]",
        ]
    ]
    assert "withheld" in r.stderr
    # incident logic unchanged: the same incident does not page twice
    r2 = box.run("page", "--key", "k5", "again", "again", env_extra=extra)
    assert r2.returncode == 0 and "already paged" in r2.stdout and len(box.sent()) == 1
