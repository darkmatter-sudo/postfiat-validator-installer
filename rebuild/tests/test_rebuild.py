#!/usr/bin/env python3
"""Offline tests for rebuild_lib.py: stack.list ordering, preflight isolation refusals, the
REPRODUCED/MISSING/EXTRA/DIFFERENT classifier and the teardown leftover check.

Run: python3 -u rebuild/tests/test_rebuild.py   (stdlib only). RB_DIR points at a mutant copy (tests/mutate.py).
Prints one PASS/FAIL line per check and 'RESULT: PASS|FAIL (n checks)'.
"""

import atexit
import base64
import copy
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
RB = os.environ.get("RB_DIR") or os.path.dirname(HERE)
LIB = os.path.join(RB, "rebuild_lib.py")
sys.path.insert(0, RB)
import rebuild_lib as rl

results = []


def check(name, cond, detail=""):
    results.append(bool(cond))
    print(
        f"{'PASS' if cond else 'FAIL'} {name}"
        + (f" -- {detail}" if detail and not cond else "")
    )


def raises(fn, *a):
    try:
        fn(*a)
    # a mutant may raise something else: that is a FAIL line, not a crash
    except Exception as e:  # noqa: BLE001
        return f"{type(e).__name__}: {e}"
    return None


def safe(fn, *a, default=None):
    try:
        return fn(*a)
    # report as a FAIL line, keep running the other checks
    except Exception as e:  # noqa: BLE001
        check(f"{fn.__name__} raised", False, f"{type(e).__name__}: {e}")
        return default


def run(*args):
    p = subprocess.run(
        [sys.executable, LIB, *args],
        check=False,
        capture_output=True,
        text=True,
        timeout=30,
    )
    return p.returncode, p.stdout, p.stderr


TMP = tempfile.mkdtemp(
    prefix="rbtest-",
    dir=os.environ.get("TEST_TMPDIR") or os.path.expanduser("~/.cache"),
)
atexit.register(shutil.rmtree, TMP, True)


def tmpf(name, text):
    p = os.path.join(TMP, name)
    with open(p, "w", encoding="utf-8") as f:
        f.write(text)
    return p


# ---------- stack.list ----------
GOOD = "# c\n10 base - bash install.sh\n\n20 restore base rb-restore\n30 exp base,restore rb-manifest exporter x\n"
s = safe(rl.parse_stack, GOOD, default=[{}, {}, {}])
check(
    "stack: parses 3 steps in order",
    [x.get("step") for x in s] == ["base", "restore", "exp"],
)
check("stack: command keeps its spaces", s[2].get("cmd") == "rb-manifest exporter x")
check("stack: after list split", s[2].get("after") == ["base", "restore"])
check("stack: '-' means no deps", s[0].get("after") == [])
e = raises(rl.parse_stack, "10 base - a\n10 x base b\n")
check("stack: equal ORDER refused", e and "not greater" in e, e)
e = raises(rl.parse_stack, "20 base - a\n10 x base b\n")
check("stack: decreasing ORDER refused", e and "not greater" in e, e)
e = raises(rl.parse_stack, "10 base - a\n20 x later b\n30 later base c\n")
check("stack: dependency on a LATER step refused", e and "not an earlier step" in e, e)
e = raises(rl.parse_stack, "10 base - a\n20 x nope b\n")
check("stack: unknown dependency refused", e and "'nope'" in e, e)
e = raises(rl.parse_stack, "10 base - a\n20 base - b\n")
check("stack: duplicate step refused", e and "duplicate" in e, e)
e = raises(rl.parse_stack, "10 other - a\n")
check("stack: first step must be base", e and "first step" in e, e)
e = raises(rl.parse_stack, "10 base -\n")
check("stack: missing command refused", e and "need ORDER" in e, e)
e = raises(rl.parse_stack, "x base - a\n")
check("stack: non-integer ORDER refused", e and "not an integer" in e, e)
e = raises(rl.parse_stack, "10 Base - a\n")
check("stack: bad step name refused", e and "bad STEP" in e, e)
e = raises(rl.parse_stack, "# only comments\n")
check("stack: empty stack refused", e and "no steps" in e, e)
e = raises(rl.parse_stack, "10 base - a\n20 x base, b\n")
check("stack: empty dep name refused", e and "not an earlier step" in e, e)

with open(os.path.join(RB, "stack.list"), encoding="utf-8") as fh:
    real = safe(rl.parse_stack, fh.read(), default=[])
names = [x["step"] for x in real]


def idx(n):
    return names.index(n) if n in names else -1


check("stack.list (repo): parses", len(real) >= 30, len(real))
check(
    "stack.list (repo): the integrity manifest is written last (baseline, then only unitguard, the profile applies"
    " and their accepts)",
    names[-1:] == ["rebaseline2"]
    and real[-1]["cmd"].startswith("pft-integrity accept ")
    and real[idx("rebaseline")]["cmd"].startswith("pft-integrity accept ")
    and names[idx("baseline") + 1 :]
    == [
        "firstrun",
        "unitguard",
        "rebaseline",
        "aaapply",
        "scapply",
        "egressfix",
        "rebaseline2",
    ],
    names[-4:],
)
check(
    "stack.list (repo): the profile applies go through their rb-limit, egressfix reapplies pft-egress after them",
    all(idx(n) >= 0 for n in ("aaapply", "scapply", "egressfix"))
    and "rb-limit apparmor-nested pft-apparmor apply" in real[idx("aaapply")]["cmd"]
    and "rb-limit kernel-audit pft-seccomp apply" in real[idx("scapply")]["cmd"]
    and real[idx("egressfix")]["cmd"].startswith(
        "systemctl start pft-egress-reapply@postfiatd.service; rc=$?;"
    )
    and real[idx("egressfix")]["cmd"].endswith(
        "[ \"$rc\" = 0 ] && iptables -S DOCKER-USER | grep -q -- '-j PFT-EGRESS'"
    ),
    [
        real[idx(n)]["cmd"][:80]
        for n in ("aaapply", "scapply", "egressfix")
        if idx(n) >= 0
    ],
)
check(
    "stack.list (repo): egresswait requires the egress dead-man PASS before the profile applies stop the node (run 28)",
    idx("egress") < idx("egresswait") < idx("aaapply")
    and "egresswait" in real[idx("aaapply")]["after"]
    and "systemctl is-active -q pft-egress-deadman@postfiatd || break"
    in real[idx("egresswait")]["cmd"]
    and real[idx("egresswait")]["cmd"].endswith(
        "jq -e -r .deadman_passed_at /var/lib/pft-egress/postfiatd.json"
    ),
    real[idx("egresswait")]["cmd"][-80:] if idx("egresswait") >= 0 else "missing",
)
with open(os.path.join(RB, "pft-rebuild-drill.sh"), encoding="utf-8") as fh:
    _drill = fh.read()
_sec6 = _drill[_drill.find('echo "== 6. diff sandbox vs live"') :]
_pull = _sec6.find("sandbox-manifest.tsv")
_acc = _sec6.find(
    'sx pft-integrity accept --reason "rebuild drill: final sandbox state for the diff"'
)
check(
    "drill: section 6 re-collects the sandbox manifest with accept (baseline refuses an existing one, run 30)"
    " before pulling it",
    0 <= _acc < _pull and "sx pft-integrity baseline" not in _sec6,
    (_acc, _pull),
)
check(
    "stack.list (repo): restore before backup",
    idx("restore") < idx("backup"),
)
check(
    "stack.list (repo): exporter before every textfile collector",
    all(idx("exporter") < idx(x["step"]) for x in real if "exporter" in x["after"]),
)
REPO = os.path.dirname(
    os.path.dirname(HERE)
)  # the repo, also when RB_DIR is a mutant copy
with open(os.path.join(REPO, "fleet", "manifest.tsv"), encoding="utf-8") as fh:
    manifest_addons = {
        ln.split()[0] for ln in fh if ln.strip() and not ln.startswith("#")
    }
check(
    "stack.list (repo): every fleet add-on has a step",
    manifest_addons <= set(names),
    sorted(manifest_addons - set(names)),
)


# quiet-alerts: legacy digest installs need LEGACY_DIGEST=1, pft-digest replaces their timers, and pft-push's state
# dir exists before unitguard applies the profiles that write it (task_2b903 run 01: steps 315/316 rc 3, 336 rc 1)
def _cmd(n):
    return real[idx(n)]["cmd"] if idx(n) >= 0 else ""


check(
    "stack.list (repo): upstreamwatch/valwatch --digest run with LEGACY_DIGEST=1 (task_2b903 run 01 rc 3)",
    all(
        f"LEGACY_DIGEST=1 bash {a}/install.sh --digest" in _cmd(a)
        and _cmd(a).count("--digest") == 1
        for a in ("upstreamwatch", "valwatch")
    ),
    [_cmd(a) for a in ("upstreamwatch", "valwatch")],
)
check(
    "stack.list (repo): digest runs digest/install.sh after authwatch, valwatch and upstreamwatch",
    _cmd("digest") == "bash digest/install.sh"
    and all(
        0 <= idx(a) < idx("digest") for a in ("authwatch", "valwatch", "upstreamwatch")
    ),
    _cmd("digest"),
)
check(
    "stack.list (repo): quiet-alerts creates /var/lib/pft-push + installs pft-push before unitguard (run 01 226/NAMESPACE)",
    _cmd("quiet-alerts").startswith(
        "install -d -m 750 -o root -g root /var/lib/pft-push && "
    )
    and "rb-manifest quiet-alerts" in _cmd("quiet-alerts")
    and "quiet-alerts"
    in (real[idx("unitguard")]["after"] if idx("unitguard") >= 0 else []),
    _cmd("quiet-alerts"),
)
# release-scoped exceptions (task_2b903 24.04 run 01): read only for a non-22.04 image, only stock-file/sshd keys
check(
    "drill: exceptions-<release>.list is added only when the image is not ubuntu:22.04",
    'if [ "$IMAGE" != ubuntu:22.04 ] && [ -f "$HERE/exceptions-$rel.list" ]; then'
    in _drill
    and '--exceptions "$exc" --json' in _drill
    and '--exceptions "$EXC"' not in _drill,
)
with open(os.path.join(RB, "exceptions-24.04.list"), encoding="utf-8") as fh:
    _rel_exc = safe(rl.parse_exceptions, fh.read(), default=[])
check(
    "exceptions-24.04.list: parses, >= 1 line, every line a reason, keys only stock sched:/sshd:effective items",
    len(_rel_exc) >= 1
    and all(why.strip() for _, _, why in _rel_exc)
    and all(
        k.startswith("sched:/etc/cron") or k in ("sched:/etc/crontab", "sshd:effective")
        for k, _, _ in _rel_exc
    ),
    _rel_exc,
)
_ssh = _cmd("sshharden")
check(
    "stack.list (repo): sshharden checks the 3 hardened values in sshd -T via here-strings (no grep -q pipe)",
    all(
        v in _ssh
        for v in (
            "grep -qx 'x11forwarding no' <<<\"$e\"",
            "grep -qx 'maxauthtries 4' <<<\"$e\"",
            "permitrootlogin (prohibit-password|without-password)",
        )
    )
    and "| grep -q" not in _ssh,
    _ssh,
)
rc, out, _ = run("stack", os.path.join(RB, "stack.list"), "--json")
check(
    "cli stack --json: exit 0 + JSON list",
    rc == 0 and json.loads(out)[0]["step"] == "base",
    rc,
)
rc, _, err = run("stack", tmpf("bad.list", "10 x - a\n"))
check("cli stack: invalid -> exit 3", rc == 3 and "first step" in err, (rc, err))

BS = "# c\n10 base - bash install.sh\n20 dj base printf '{\"a\":1}\\n' > /etc/x.json &&\tcat /etc/x.json\n"
rc, out, err = run("stack", tmpf("bs.list", BS), "--rows")
rows = [ln.split("\t") for ln in out.splitlines()]
dec = (
    [base64.b64decode(r[2]).decode() for r in rows]
    if rc == 0 and all(len(r) == 3 for r in rows)
    else []
)
check(
    "stack --rows: command bytes (backslash, quotes, tab) survive the step loop encoding",
    [r[:2] for r in rows] == [["10", "base"], ["20", "dj"]]
    and dec[1:] == ["printf '{\"a\":1}\\n' > /etc/x.json &&\tcat /etc/x.json"],
    (rc, out, err),
)

# ---------- preflight ----------
INST = {
    "expanded_config": {
        "security.nesting": "true",
        "limits.cpu": "2",
        "limits.memory": "3GiB",
    },
    "expanded_devices": {
        "root": {"type": "disk", "path": "/", "pool": "pftrb"},
        "eth0": {"type": "nic", "network": "pftrb0", "name": "eth0"},
    },
}
BR = {
    "name": "pftrb0",
    "type": "bridge",
    "managed": True,
    "config": {"ipv4.nat": "true", "ipv6.address": "none"},
}
check(
    "preflight: clean sandbox isolated",
    rl.preflight(INST, BR) == [],
    rl.preflight(INST, BR),
)


def mut(fn):
    i = copy.deepcopy(INST)
    fn(i)
    return rl.preflight(i, BR)


def has(refs, word):
    return any(word in r for r in refs)


VOL = {
    "type": "disk",
    "pool": "pftrb",
    "source": "rb-containerd",
    "path": "/var/lib/containerd",
}
r = mut(lambda i: i["expanded_devices"].update({"rb-containerd": dict(VOL)}))
check("preflight: custom volume on the sandbox pool accepted", r == [], r)
r = mut(
    lambda i: i["expanded_devices"].update({"rb-containerd": dict(VOL, pool="default")})
)
check(
    "preflight: custom volume on another pool refused",
    has(r, "not the sandbox pool"),
    r,
)
r = mut(lambda i: i["expanded_config"].update({"security.privileged": "true"}))
check("preflight: privileged refused", has(r, "privileged"), r)
r = mut(lambda i: i["expanded_config"].pop("security.nesting"))
check("preflight: no nesting refused", has(r, "nesting"), r)
r = mut(lambda i: i["expanded_config"].pop("limits.memory"))
check("preflight: no memory cap refused", has(r, "limits.memory"), r)
r = mut(lambda i: i["expanded_config"].pop("limits.cpu"))
check("preflight: no cpu cap refused", has(r, "limits.cpu"), r)
for src in (
    "/var/lib/docker/volumes/postfiatd_data/_data",
    "/opt/postfiatd",
    "/etc/pft-kernwatch.env",
    "/var/lib/pft-integrity",
    "/",
    "/srv/../opt/postfiatd",
):
    r = mut(
        lambda i, s=src: i["expanded_devices"].update(
            {"d": {"type": "disk", "path": "/x", "source": s}}
        )
    )
    check(f"preflight: live disk source {src} refused", has(r, "live host state"), r)
r = mut(
    lambda i: i["expanded_devices"].update(
        {"d": {"type": "disk", "path": "/x", "source": "/srv/pftrb-cache"}}
    )
)
check("preflight: unrelated disk source allowed", r == [], r)
for listen in (
    "tcp:0.0.0.0:2559",
    "tcp:127.0.0.1:5005",
    "udp:[::]:51235",
    "tcp:0.0.0.0:2500-2600",
):
    r = mut(
        lambda i, l=listen: i["expanded_devices"].update(
            {"p": {"type": "proxy", "listen": l, "connect": "tcp:127.0.0.1:2559"}}
        )
    )
    check(f"preflight: proxy {listen} refused", has(r, "live port"), r)
r = mut(
    lambda i: i["expanded_devices"].update(
        {"p": {"type": "proxy", "listen": "tcp:127.0.0.1:18080"}}
    )
)
check("preflight: proxy on other port allowed", r == [], r)
r = mut(
    lambda i: i["expanded_devices"].update(
        {"eth1": {"type": "nic", "nictype": "macvlan", "parent": "eth0"}}
    )
)
check("preflight: macvlan nic refused", has(r, "bypasses"), r)
r = mut(lambda i: i["expanded_devices"]["eth0"].update({"network": "lxdbr0"}))
check("preflight: nic on another bridge refused", has(r, "not on sandbox bridge"), r)
r = mut(
    lambda i: i["expanded_devices"].update(
        {"g": {"type": "unix-char", "source": "/dev/kvm"}}
    )
)
check("preflight: host device passthrough refused", has(r, "passthrough"), r)
b2 = dict(BR, config={"ipv4.nat": "true", "ipv6.address": "fd42::1/64"})
check("preflight: IPv6 bridge refused", has(rl.preflight(INST, b2), "NAT-only"))
b3 = dict(BR, managed=False)
check("preflight: unmanaged bridge refused", has(rl.preflight(INST, b3), "LXD-managed"))
TOPIC = "pft-live-topic-abc123"
r = rl.preflight(
    INST, BR, [TOPIC], [("/etc/pft-rebuild/ntfy.env", f"NTFY_TOPIC={TOPIC}\n")]
)
check("preflight: live topic in sandbox file refused", has(r, "live ntfy topic"), r)
check(
    "preflight: refusal text does not print the topic",
    not any(TOPIC in x for x in r),
    r,
)
r = rl.preflight(
    INST, BR, [TOPIC], [("/e", "NTFY_URL=https://ntfy.sh/some-other-topic\n")]
)
check("preflight: any ntfy URL in sandbox file refused", has(r, "ntfy URL"), r)
check(
    "preflight: ntfy URL redacted in refusal",
    not any("some-other-topic" in x for x in r),
    r,
)
r = rl.preflight(
    INST, BR, [TOPIC], [("/e", "NTFY_URL=http://127.0.0.1:9/rebuild-blackhole\n")]
)
check("preflight: blackhole sink allowed", r == [], r)
ip, bp = tmpf("i.json", json.dumps(INST)), tmpf("b.json", json.dumps(BR))
rc, out, _ = run("preflight", ip, bp)
check("cli preflight: isolated -> exit 0", rc == 0 and "ISOLATED" in out, (rc, out))
bad = copy.deepcopy(INST)
bad["expanded_devices"]["p"] = {"type": "proxy", "listen": "tcp:0.0.0.0:2559"}
rc, out, _ = run("preflight", tmpf("ib.json", json.dumps(bad)), bp)
check("cli preflight: refused -> exit 4", rc == 4 and "REFUSE" in out, (rc, out))
envf = tmpf("ntfy.env", f"NTFY_TOPIC={TOPIC}\n")
rc, out, _ = run("preflight", ip, bp, "--live-topic", TOPIC, "--sandbox-file", envf)
check(
    "cli preflight: --live-topic/--sandbox-file wired",
    rc == 4 and "live ntfy topic" in out,
    (rc, out),
)

# ---------- diff ----------
LIVE = "# hdr\nbin:a\tsha256\t111\nbin:a\tmtime\t5\nbin:b\tsha256\t222\nunit:x\tenabled\tenabled\nbin:c\tmode\t755\n"
SAND = "bin:a\tsha256\t111\nbin:a\tmtime\t9\nbin:b\tsha256\t999\nbin:d\tsha256\t444\nbin:c\tmode\t755\n"
lm, sm = rl.parse_manifest(LIVE), rl.parse_manifest(SAND)
rows = {r["key"]: r for r in rl.classify(lm, sm)}
check(
    "diff: same bytes, different mtime -> REPRODUCED",
    rows["bin:a"]["class"] == "REPRODUCED",
    rows["bin:a"],
)
check(
    "diff: different sha -> DIFFERENT",
    rows["bin:b"]["class"] == "DIFFERENT" and rows["bin:b"]["attrs"] == ["sha256"],
)
check("diff: live only -> MISSING", rows["unit:x"]["class"] == "MISSING")
check("diff: sandbox only -> EXTRA", rows["bin:d"]["class"] == "EXTRA")
check("diff: identical -> REPRODUCED", rows["bin:c"]["class"] == "REPRODUCED")
lm2, sm2 = rl.parse_manifest("k\ta\t1\n"), rl.parse_manifest("k\ta\t1\nk\tb\t2\n")
check(
    "diff: attr present only in sandbox -> DIFFERENT",
    rl.classify(lm2, sm2)[0]["class"] == "DIFFERENT",
)
sm_ = rl.summarize(rl.classify(lm, sm))
check(
    "diff: summary counts",
    (sm_["REPRODUCED"], sm_["MISSING"], sm_["EXTRA"], sm_["DIFFERENT"], sm_["open"])
    == (2, 1, 1, 1, 2),
    sm_,
)
exc = rl.parse_exceptions(
    "# c\nunit:x * cross-host unit, needs the sentry\nbin:b sha256 host-specific\n"
)
rows = {r["key"]: r for r in rl.classify(lm, sm, exc)}
check(
    "diff: exception covers MISSING item",
    rows["unit:x"]["exception"] == "cross-host unit, needs the sentry",
)
check(
    "diff: exception covers DIFFERENT attr",
    rows["bin:b"]["exception"] == "host-specific",
)
check(
    "diff: excepted items are not open", rl.summarize(list(rows.values()))["open"] == 0
)
exc2 = rl.parse_exceptions("bin:b mode wrong attr\n")
r2 = {r["key"]: r for r in rl.classify(lm, sm, exc2)}
check(
    "diff: exception for another attr does not cover", r2["bin:b"]["exception"] is None
)
lm3 = rl.parse_manifest("k\ta\t1\nk\tb\t1\n")
sm3 = rl.parse_manifest("k\ta\t2\nk\tb\t2\n")
r3 = rl.classify(lm3, sm3, rl.parse_exceptions("k a only a\n"))
check("diff: partial attr exception leaves item open", r3[0]["exception"] is None)
e = raises(rl.parse_manifest, "bin:a sha256 111\n")
check("diff: malformed manifest line refused", e and "KEY<TAB>" in e, e)
e = raises(rl.parse_exceptions, "bin:a sha256\n")
check("diff: exception without reason refused", e and "REASON" in e, e)
FL = {
    "addons": [{"addon": "kernwatch", "state": "CURRENT"}],
    "files": [
        {"path": "/usr/local/bin/pft-kernwatch", "sha256": "aa", "state": "CURRENT"}
    ],
    "units": [
        {"unit": "pft-kernwatch.timer", "enabled": "enabled", "active": "active"}
    ],
}
FS = {
    "addons": [{"addon": "kernwatch", "state": "CURRENT"}],
    "files": [
        {"path": "/usr/local/bin/pft-kernwatch", "sha256": "aa", "state": "CURRENT"}
    ],
    "units": [
        {"unit": "pft-kernwatch.timer", "enabled": "enabled", "active": "inactive"}
    ],
}
fr = {r["key"]: r["class"] for r in rl.classify(rl.fleet_items(FL), rl.fleet_items(FS))}
check("diff: fleet active state not compared", set(fr.values()) == {"REPRODUCED"}, fr)
FS2 = copy.deepcopy(FS)
FS2["addons"][0]["state"] = "MISSING"
fr = {
    r["key"]: r["class"] for r in rl.classify(rl.fleet_items(FL), rl.fleet_items(FS2))
}
check(
    "diff: fleet add-on state change -> DIFFERENT",
    fr["addon:kernwatch"] == "DIFFERENT",
    fr,
)
# add-on state follows its files: excepted only when every differing file of the add-on is excepted
FL3 = copy.deepcopy(FL)
FL3["addons"] = [{"addon": "apparmor", "state": "CURRENT"}]
FL3["files"] = [
    {
        "addon": "apparmor",
        "path": "/usr/local/bin/pft-apparmor",
        "sha256": "aa",
        "state": "CURRENT",
    },
    {
        "addon": "apparmor",
        "path": "/etc/systemd/system/pft-apparmor-pull.timer",
        "sha256": "bb",
        "state": "CURRENT",
    },
]
FS3 = copy.deepcopy(FL3)
FS3["addons"][0]["state"] = "MISSING"
FS3["files"] = FS3["files"][:1]
exc3 = rl.parse_exceptions("file:/etc/systemd/system/pft-*-pull* * cross-host\n")
fr = {r["key"]: r for r in rl.classify(rl.fleet_items(FL3), rl.fleet_items(FS3), exc3)}
check(
    "diff: add-on state excepted when its only differing file is excepted",
    fr["addon:apparmor"]["exception"]
    and "1 differing file" in fr["addon:apparmor"]["exception"],
    fr["addon:apparmor"],
)
fr = {r["key"]: r for r in rl.classify(rl.fleet_items(FL3), rl.fleet_items(FS3))}
check(
    "diff: add-on state stays open when the file is not excepted",
    not fr["addon:apparmor"]["exception"],
    fr,
)
FS4 = copy.deepcopy(FS3)
FS4["files"][0]["sha256"] = "zz"
fr = {r["key"]: r for r in rl.classify(rl.fleet_items(FL3), rl.fleet_items(FS4), exc3)}
check(
    "diff: add-on state stays open when one differing file is open",
    not fr["addon:apparmor"]["exception"]
    and not fr["file:/usr/local/bin/pft-apparmor"]["exception"],
    fr,
)
FS5 = copy.deepcopy(FL3)
FS5["addons"][0]["state"] = "BEHIND"
fr = {r["key"]: r for r in rl.classify(rl.fleet_items(FL3), rl.fleet_items(FS5), exc3)}
check(
    "diff: add-on state with no differing file stays open",
    not fr["addon:apparmor"]["exception"],
    fr,
)
tbl = rl.render_table(rl.classify(lm, sm, exc), rl.summarize(rl.classify(lm, sm, exc)))
check("diff: table hides REPRODUCED by default", "bin:a" not in tbl and "bin:b" in tbl)
check("diff: table shows exception reason", "[exception: host-specific]" in tbl)
check(
    "diff: table summary line",
    tbl.splitlines()[-1].startswith(
        "SUMMARY: REPRODUCED=2 MISSING=1 EXTRA=1 DIFFERENT=1"
    ),
)
lp, sp = tmpf("l.tsv", LIVE), tmpf("s.tsv", SAND)
rc, out, _ = run("diff", lp, sp, "--json")
j = json.loads(out) if rc in (0, 1) else {}
check(
    "cli diff --json: exit 1 with open items",
    rc == 1 and j["summary"]["open"] == 2,
    (rc, out[:200]),
)
check(
    "cli diff --json: every item has a class",
    all(i["class"] in rl.CLASSES for i in j.get("items", [])),
)
ep = tmpf("exc.list", "unit:x * cross-host\nbin:b sha256 host-specific\n")
rc, out, _ = run("diff", lp, sp, "--exceptions", ep)
check(
    "cli diff: all open items excepted -> exit 0",
    rc == 0 and "open=0" in out,
    (rc, out),
)
flp, fsp = tmpf("fl.json", json.dumps(FL)), tmpf("fs.json", json.dumps(FS2))
rc, out, _ = run(
    "diff", lp, sp, "--live-fleet", flp, "--sandbox-fleet", fsp, "--exceptions", ep
)
check("cli diff: fleet items merged", rc == 1 and "addon:kernwatch" in out, (rc, out))
rc, _, err = run("diff", lp, sp, "--live-fleet", flp)
check("cli diff: one-sided fleet refused (exit 3)", rc == 3, (rc, err))

# ---------- teardown ----------
before = "instance none\nnet lxdbr-x\n"
check("teardown: identical -> no leftovers", rl.leftovers(before, before) == [])
check(
    "teardown: new item -> leftover",
    rl.leftovers(before, before + "net pftrb0\n") == ["net pftrb0"],
)
check(
    "teardown: removed item is not a leftover",
    rl.leftovers(before, "instance none\n") == [],
)
rc, out, _ = run(
    "teardown",
    tmpf("b.txt", before),
    tmpf("a.txt", before + "iptables -A DOCKER-USER -i pftrb0\n"),
)
check("cli teardown: leftover -> exit 1", rc == 1 and "INCOMPLETE" in out, (rc, out))
rc, out, _ = run("teardown", tmpf("b2.txt", before), tmpf("a2.txt", before))
check("cli teardown: clean -> exit 0", rc == 0 and "CLEAN" in out, (rc, out))

# ---------- teardown (shell, against stub lxc + iptables) ----------
SCRIPT = os.path.join(RB, "pft-rebuild-drill.sh")
STUB = os.path.join(HERE, "stub_host.py")
for tool in ("lxc", "iptables", "nft"):
    tmpf(tool, f'#!/bin/sh\nexec {sys.executable} {STUB} {tool} "$@"\n')
    os.chmod(os.path.join(TMP, tool), 0o755)
OTHER_FWD = "-j DOCKER-USER"


def teardown_case(state, extra_env=None, args=("teardown", "--yes")):
    sp, cp = tmpf("state.json", json.dumps(state)), tmpf("calls.txt", "")
    env = dict(
        os.environ,
        RB_TEST="1",
        RB_LXC=os.path.join(TMP, "lxc"),
        RB_IPT=os.path.join(TMP, "iptables"),
        RB_NFT=os.path.join(TMP, "nft"),
        RB_STATE=os.path.join(TMP, "rbstate"),
        RB_STUB_STATE=sp,
        RB_STUB_CALLS=cp,
        **(extra_env or {}),
    )
    os.makedirs(env["RB_STATE"], exist_ok=True)
    p = subprocess.run(
        ["bash", SCRIPT, *args],
        capture_output=True,
        text=True,
        env=env,
        timeout=60,
        check=False,
        stdin=subprocess.DEVNULL,
    )
    with open(sp, encoding="utf-8") as fh:
        return p.returncode, p.stdout + p.stderr, json.load(fh)


FULL = {
    "instances": ["pftrb-sbx", "other-ct"],
    "networks": ["pftrb0", "lxdbr0"],
    "pools": ["pftrb", "default"],
    "images": ["abc123", "keepme"],
    "chains": {
        "FORWARD": [
            "-o pftrb0 -j PFT-REBUILD",
            "-i pftrb0 -j PFT-REBUILD",
            "-i pftrb0 -j PFT-REBUILD",
            OTHER_FWD,
        ],
        "INPUT": ["-i pftrb0 -j PFT-REBUILD-IN", "-j ufw-before-input"],
        "PFT-REBUILD": ["-j DROP"],
        "PFT-REBUILD-IN": ["-j DROP"],
        "DOCKER-USER": ["-j RETURN"],
    },
    "nft": {"inet lxd": ""},
    "volumes": ["pftrb/rb-docker", "pftrb/rb-containerd", "default/keepvol"],
}
MARK = os.path.join("rbstate", "nft-lxd.created")
os.makedirs(os.path.join(TMP, "rbstate"), exist_ok=True)
tmpf(os.path.join("rbstate", "image.fp"), "abc123\n")  # the image this run downloaded
tmpf(MARK, "")  # the run created table inet lxd
rc, out, st = teardown_case(FULL)
check("teardown: exit 0 on success", rc == 0, (rc, out[-300:]))
check(
    "teardown: sandbox instance/network/pool deleted, others kept",
    (st["instances"], st["networks"], st["pools"])
    == (["other-ct"], ["lxdbr0"], ["default"]),
    st,
)
check(
    "teardown: only the image this run downloaded deleted",
    st["images"] == ["keepme"],
    st["images"],
)
check(
    "teardown: every jump removed (also a duplicate), other rules kept",
    st["chains"]["FORWARD"] == [OTHER_FWD]
    and st["chains"]["INPUT"] == ["-j ufw-before-input"],
    st["chains"],
)
check(
    "teardown: both chains deleted",
    "PFT-REBUILD" not in st["chains"] and "PFT-REBUILD-IN" not in st["chains"],
)
check("teardown: DOCKER-USER untouched", st["chains"]["DOCKER-USER"] == ["-j RETURN"])
check("teardown: reports complete", "teardown complete" in out, out[-200:])
check(
    "teardown: both custom volumes deleted (before the pool), other pool's volume kept",
    st.get("volumes") == ["default/keepvol"],
    st.get("volumes"),
)
check(
    "teardown: empty nft table inet lxd the run created is deleted",
    st.get("nft") == {},
    st.get("nft"),
)
rc, out, st2 = teardown_case(st)
check(
    "teardown: idempotent on a clean host (exit 0)",
    rc == 0 and st2 == st,
    (rc, out[-200:]),
)
rc, out, st3 = teardown_case(json.loads(json.dumps(FULL)), {"RB_STUB_FAIL": "delete"})
check(
    "teardown: instance delete fails -> exit 5 INCOMPLETE",
    rc == 5 and "INCOMPLETE" in out and "instance pftrb-sbx" in out,
    (rc, out[-300:]),
)
rc, out, st4 = teardown_case(
    json.loads(json.dumps(FULL)), {"RB_STUB_FAIL": "X:PFT-REBUILD-IN"}
)
check(
    "teardown: input chain delete fails -> exit 5 INCOMPLETE",
    rc == 5 and "chain PFT-REBUILD-IN" in out,
    (rc, out[-300:]),
)
if os.path.exists(os.path.join(TMP, MARK)):
    os.remove(os.path.join(TMP, MARK))
rc, out, st5 = teardown_case(json.loads(json.dumps(FULL)))
check(
    "teardown: pre-existing nft table inet lxd left alone",
    rc == 0 and st5["nft"] == {"inet lxd": ""},
    (rc, st5.get("nft")),
)
tmpf(MARK, "")
busy = json.loads(json.dumps(FULL))
busy["nft"] = {"inet lxd": "  chain fwd.lxdbr0 {\n  }\n"}
rc, out, st6 = teardown_case(busy)
check(
    "teardown: nft table with chains left alone and reported INCOMPLETE",
    rc == 5 and "inet lxd" in st6["nft"] and "nft table inet lxd" in out,
    (rc, out[-300:]),
)
rc, out, _ = teardown_case(FULL, args=("teardown",))
check("teardown: refuses without --yes (exit 3)", rc == 3, rc)

# ---------- rb-manifest / rb-fleet-conf (shell, stub install/systemctl/chown) ----------
BIN = os.path.join(RB, "bin")
SB = os.path.join(TMP, "stubbin")
os.makedirs(SB, exist_ok=True)
for tool in ("install", "systemctl", "chown"):
    tmpf(f"stubbin/{tool}", f'#!/bin/sh\necho "{tool} $*" >> "$RB_STUB_CALLS"\n')
    os.chmod(os.path.join(SB, tool), 0o755)


def helper(name, repo, extra_env=None, args=()):
    calls = tmpf("hcalls.txt", "")
    env = dict(
        os.environ,
        PATH=SB + ":" + os.environ["PATH"],
        RB_STUB_CALLS=calls,
        **(extra_env or {}),
    )
    p = subprocess.run(
        ["bash", os.path.join(BIN, name), *args],
        cwd=repo,
        capture_output=True,
        text=True,
        env=env,
        timeout=60,
        check=False,
        stdin=subprocess.DEVNULL,
    )
    with open(calls, encoding="utf-8") as fh:
        return p.returncode, p.stdout + p.stderr, fh.read().splitlines()


MR = os.path.join(TMP, "mrepo")
U = "/etc/systemd/system/"
for f, body in {
    "x/long.service": "[Service]\nExecStart=/bin/true\n[Install]\nWantedBy=multi-user.target\n",
    "x/tick.service": "[Service]\nType=oneshot\n[Install]\nWantedBy=multi-user.target\n",
    "x/tick.timer": "[Timer]\nOnCalendar=hourly\n",
    "x/static.service": "[Service]\nType=oneshot\n",
    "x/inst@.service": "[Service]\n[Install]\nWantedBy=multi-user.target\n",
    "x/tool.sh": "#!/bin/sh\n",
}.items():
    os.makedirs(os.path.join(MR, "x"), exist_ok=True)
    tmpf(f"mrepo/{f}", body)
os.makedirs(os.path.join(MR, "fleet"), exist_ok=True)
tmpf(
    "mrepo/fleet/manifest.tsv",
    "".join(
        f"x\tx/{n}\t{U}{n}\t0644\tboth\n"
        for n in (
            "long.service",
            "tick.service",
            "tick.timer",
            "static.service",
            "inst@.service",
        )
    )
    + "x\tx/tool.sh\t/usr/local/bin/tool\t0755\tvalidator\ny\tx/tool.sh\t/usr/local/bin/y\t0755\tsentry\n",
)
rc, out, calls = helper("rb-manifest", MR, args=("x",))
en = [c for c in calls if c.startswith("systemctl enable")]
check(
    "rb-manifest: installs every validator/both row (6)",
    rc == 0 and sum(c.startswith("install ") for c in calls) == 6,
    (rc, out[-300:]),
)
check(
    "rb-manifest: enables the timer and the long-running service only",
    sorted(en)
    == ["systemctl enable --now long.service", "systemctl enable --now tick.timer"],
    en,
)
rc, out, _ = helper("rb-manifest", MR, args=("y",))
check(
    "rb-manifest: no validator/both rows -> exit 1",
    rc == 1 and "no validator/both rows" in out,
    (rc, out),
)

FR = os.path.join(TMP, "frepo")
os.makedirs(os.path.join(FR, "fleet"), exist_ok=True)
shutil.copy(
    os.path.join(REPO, "fleet", "fleet.conf.example"),
    os.path.join(FR, "fleet"),
)
shutil.copy(
    os.path.join(REPO, "fleet", "hosts.conf.example"),
    os.path.join(FR, "fleet"),
)
subprocess.run(["git", "init", "-q", FR], check=True)
subprocess.run(
    [
        "git",
        "-C",
        FR,
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@t",
        "commit",
        "-q",
        "--allow-empty",
        "-m",
        "t",
    ],
    check=True,
)
head = subprocess.run(
    ["git", "-C", FR, "rev-parse", "HEAD"], capture_output=True, text=True, check=True
).stdout.strip()


def readf(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


FE = os.path.join(TMP, "fleetetc")
os.makedirs(FE, exist_ok=True)  # install -d is stubbed
rc, out, calls = helper("rb-fleet-conf", FR, {"RB_FLEET_ETC": FE})
fc = readf(os.path.join(FE, "fleet.conf")) if rc == 0 else ""
hc = readf(os.path.join(FE, "hosts.conf")) if rc == 0 else ""
check(
    "rb-fleet-conf: REPO = sandbox checkout, REF = its HEAD commit",
    f"\nREPO={os.path.realpath(FR)}\n" in fc and f"\nREF={head}\n" in fc,
    (rc, out[-300:]),
)
hosts = [ln.split() for ln in hc.splitlines() if ln.startswith("host ")]
check(
    "rb-fleet-conf: hosts.conf lists only the local validator",
    hosts == [["host", "validator", "local", "-", "postfiatd", "validator"]],
    hosts,
)
with open(os.path.join(FE, "hosts.conf"), "w", encoding="utf-8") as fh:
    fh.write("host keep local - postfiatd validator\n")
rc, out, _ = helper("rb-fleet-conf", FR, {"RB_FLEET_ETC": FE})
check(
    "rb-fleet-conf: an existing file is left alone",
    rc == 0
    and readf(os.path.join(FE, "hosts.conf"))
    == "host keep local - postfiatd validator\n",
    (rc, out),
)

# rb-limit: only the declared signature, only inside an lxc container, turns a failure into SANDBOX_LIMIT
tmpf(
    "stubbin/systemd-detect-virt",
    '#!/bin/sh\necho "${RB_STUB_VIRT:-none}"\n[ "${RB_STUB_VIRT:-none}" != none ]\n',
)
os.chmod(os.path.join(SB, "systemd-detect-virt"), 0o755)
KMSG = "kernwatch_parse: Data from the specified boot (7ccb0487586944b6aabfccb2eec9699e) is not available: No such boot ID in journal"
lim_cases = (
    ("signature in lxc -> 0 + SANDBOX_LIMIT", "lxc", f"echo '{KMSG}'; exit 1", 0, True),
    ("success passes through", "lxc", "echo fine", 0, False),
    (
        "other failure in lxc keeps rc",
        "lxc",
        "echo 'container postfiatd not running'; exit 3",
        3,
        False,
    ),
    (
        "signature outside a container keeps rc",
        "none",
        f"echo '{KMSG}'; exit 1",
        1,
        False,
    ),
    ("signature on stderr counts", "lxc", f"echo '{KMSG}' >&2; exit 2", 0, True),
)
for name, virt, cmd, want, lim in lim_cases:
    rc, out, _ = helper(
        "rb-limit", TMP, {"RB_STUB_VIRT": virt}, ("kernel-log", "bash", "-c", cmd)
    )
    check(
        f"rb-limit: {name}",
        rc == want and ("SANDBOX_LIMIT kernel-log:" in out) == lim,
        (rc, out),
    )
# the two hardening limits also need the tool's own rollback PASS line (a failed rollback is never a limit)
AA_FAIL = "2026-11-05T21:41:55Z apply: health FAIL after 91 poll(s): server_state none; peers 0 < 1;"
AA_RB = (
    "2026-11-05T21:42:47Z rollback RESULT: PASS - postfiatd back under docker-default"
)
SC_FAIL = "2026-11-05T21:43:41Z apply: gate FAIL - audit log unreadable"
SC_RB = (
    "2026-11-05T21:44:46Z rollback RESULT: PASS - postfiatd back under seccomp default"
)
KM_FAIL = (
    "2026-12-09T01:15:50Z VERIFY FAILED: required:[aesni_intel: loaded but modprobe cannot resolve it;"
    "zstd_compress: loaded but modprobe cannot resolve it;] -> restoring"
)
KM_RB = "2026-12-09T01:15:50Z restored /etc/modprobe.d/60-pft-kmod.conf (sha256 absent, before-apply absent)"
hard_cases = (
    ("apparmor-nested", "fail + rollback PASS -> limit", [AA_FAIL, AA_RB], 0, True),
    ("apparmor-nested", "fail, rollback not PASS -> rc", [AA_FAIL], 1, False),
    (
        "apparmor-nested",
        "rollback PASS, other failure -> rc",
        ["apply: x", AA_RB],
        1,
        False,
    ),
    (
        "apparmor-nested",
        "server_state syncing is not the signature",
        [AA_FAIL.replace("none", "syncing"), AA_RB],
        1,
        False,
    ),
    (
        "apparmor-nested",
        "seccomp rollback line does not count",
        [AA_FAIL, SC_RB],
        1,
        False,
    ),
    ("kernel-audit", "fail + rollback PASS -> limit", [SC_FAIL, SC_RB], 0, True),
    ("kernel-audit", "fail, rollback not PASS -> rc", [SC_FAIL], 1, False),
    (
        "kernel-audit",
        "apparmor rollback line does not count",
        [SC_FAIL, AA_RB],
        1,
        False,
    ),
    (
        "kmod-container",
        "unresolvable required closure + restore -> limit",
        [KM_FAIL, KM_RB],
        0,
        True,
    ),
    ("kmod-container", "fail, no restore line -> rc", [KM_FAIL], 1, False),
    (
        "kmod-container",
        "a deny module not enforced is never the limit",
        [KM_FAIL.replace("FAILED: required", "FAILED: deny:cramfs required"), KM_RB],
        1,
        False,
    ),
    (
        "kmod-container",
        "node unhealthy after the write is never the limit",
        [
            KM_FAIL.replace("] -> restoring", "] node:[running/none/0] -> restoring"),
            KM_RB,
        ],
        1,
        False,
    ),
    (
        "kmod-container",
        "a required module that IS blocked (other reason) is never the limit",
        [
            KM_FAIL.replace(
                "zstd_compress: loaded but modprobe cannot resolve it",
                "zstd_compress: install /bin/false",
            ),
            KM_RB,
        ],
        1,
        False,
    ),
    (
        "kmod-container",
        "restore of a file that existed does not count",
        [
            KM_FAIL,
            KM_RB.replace(
                "sha256 absent, before-apply absent", "sha256 ab12, before-apply ab12"
            ),
        ],
        1,
        False,
    ),
)
for lim, name, lines, want, islim in hard_cases:
    body = "".join(f"echo '{x}'; " for x in lines) + "exit 1"
    rc, out, _ = helper(
        "rb-limit", TMP, {"RB_STUB_VIRT": "lxc"}, (lim, "bash", "-c", body)
    )
    check(
        f"rb-limit {lim}: {name}",
        rc == want and (f"SANDBOX_LIMIT {lim}:" in out) == islim,
        (rc, out),
    )
rc, out, _ = helper(
    "rb-limit",
    TMP,
    {"RB_STUB_VIRT": "none"},
    ("kernel-audit", "bash", "-c", f"echo '{SC_FAIL}'; echo '{SC_RB}'; exit 1"),
)
check(
    "rb-limit kernel-audit: outside a container keeps rc",
    rc == 1 and "SANDBOX_LIMIT" not in out,
    (rc, out),
)

rc, out, _ = helper("rb-limit", TMP, {"RB_STUB_VIRT": "lxc"}, ("nope", "true"))
check("rb-limit: unknown limit -> exit 3", rc == 3, (rc, out))

# ---------- aa-nested: host audit records (shapes from the run-22 host audit.log, pids replaced) ----------
NS = 'namespace="root//lxd-pftrb-sbx_<var-snap-lxd-common-lxd>" '


def avc(ts, op, name, ns=NS, prof="pft-postfiatd", verdict="DENIED"):
    return (
        f'type=AVC msg=audit({ts}.674:5547701): apparmor="{verdict}" operation="{op}" {ns}profile="{prof}" '
        f'name="{name}" pid=1 comm="docker-entrypoi" requested_mask="r" denied_mask="r" fsuid=1000000 ouid=1000000'
    )


LIBC = "/io.containerd.snapshotter.v1.overlayfs/snapshots/2/fs/usr/lib/x86_64-linux-gnu/libc.so.6"
AUD = [
    avc(1793916797, "file_mprotect", LIBC),
    avc(1793916858, "file_mprotect", LIBC),
    avc(1793916900, "file_mmap", "/usr/bin/bash"),
    avc(1793900000, "file_mmap", "/old"),  # before --since
    avc(1793916901, "open", "/x", prof="docker-default"),  # other profile
    avc(1793916902, "open", "/y", verdict="ALLOWED"),
    'type=SERVICE_STOP msg=audit(1793916903.1:5): pid=1 uid=0 msg="unit=x"',
]
SINCE = 1793916000
r = safe(rl.aa_nested, "\n".join(AUD), "pftrb-sbx", "pft-postfiatd", SINCE, default={})
check(
    "aa-nested: counts only DENIED for the profile in the sandbox namespace since the step start",
    r.get("sandbox") == 3
    and r.get("live") == 0
    and r.get("ops", {}).get(f"file_mprotect {LIBC}") == 2,
    r,
)
r = safe(
    rl.aa_nested,
    "\n".join(AUD + [avc(1793916950, "exec", "/usr/bin/cat", ns="")]),
    "pftrb-sbx",
    "pft-postfiatd",
    SINCE,
    default={},
)
check(
    "aa-nested: a record without namespace is the live node",
    r.get("live") == 1 and r.get("sandbox") == 3,
    r,
)
r = safe(rl.aa_nested, "\n".join(AUD), "pftrb", "pft-postfiatd", SINCE, default={})
check(
    "aa-nested: another instance name's namespace is not the sandbox",
    r.get("sandbox") == 0 and r.get("live") == 3,
    r,
)
af = tmpf("audit.txt", "\n".join(AUD) + "\n")
rc, out, _ = run(
    "aa-nested",
    af,
    "--sandbox",
    "pftrb-sbx",
    "--profile",
    "pft-postfiatd",
    "--since",
    str(SINCE),
)
check(
    "cli aa-nested: sandbox-only denials -> CONFIRMED exit 0",
    rc == 0 and "AA_NESTED: CONFIRMED" in out,
    (rc, out),
)
af2 = tmpf(
    "audit2.txt",
    "\n".join(AUD + [avc(1793916950, "exec", "/usr/bin/cat", ns="")]) + "\n",
)
rc, out, _ = run(
    "aa-nested",
    af2,
    "--sandbox",
    "pftrb-sbx",
    "--profile",
    "pft-postfiatd",
    "--since",
    str(SINCE),
)
check(
    "cli aa-nested: one live denial -> NOT CONFIRMED exit 1",
    rc == 1 and "NOT CONFIRMED" in out,
    (rc, out),
)
rc, out, _ = run(
    "aa-nested",
    af,
    "--sandbox",
    "pftrb-sbx",
    "--profile",
    "pft-postfiatd",
    "--since",
    "1793999999",
)
check(
    "cli aa-nested: no sandbox denial in the span -> exit 1",
    rc == 1 and "sandbox namespace 0" in out,
    (rc, out),
)
rc, _, _ = run("aa-nested", af, "--sandbox", "pftrb-sbx")
check("cli aa-nested: missing options -> exit 3", rc == 3)

# ---------- drill `limits --dir`: every SANDBOX_LIMIT is re-checked on the live host ----------
REPOD = os.path.dirname(RB)
LIM_AA = "SANDBOX_LIMIT apparmor-nested: nested AppArmor namespace (step rc 1)"
LIM_SC = "SANDBOX_LIMIT kernel-audit: no kernel audit log (step rc 1)"
LIM_KM = "SANDBOX_LIMIT kmod-container: host modules unresolvable (step rc 1)"
tmpf(
    "rbdocker",
    '#!/bin/sh\ncase "$3" in *AppArmorProfile*) echo "${RB_STUB_AA:-pft-postfiatd}" ;; *SecurityOpt*) echo "${RB_STUB_SECOPT:-[\\"seccomp={}\\"]}" ;; esac\n',
)
os.chmod(os.path.join(TMP, "rbdocker"), 0o755)
same_aa = os.path.join(REPOD, "apparmor/profile/pft-postfiatd")
same_sc = os.path.join(REPOD, "seccomp/profile/pft-postfiatd.json")
other = tmpf("other-profile", "not the committed profile\n")
km_live = tmpf("60-pft-kmod.conf", "install cramfs /bin/false\n")
KM_SHA = hashlib.sha256(b"install cramfs /bin/false\n").hexdigest()
tmpf("rbkmod", '#!/bin/sh\nexit "${RB_STUB_KMOD_RC:-0}"\n')
os.chmod(os.path.join(TMP, "rbkmod"), 0o755)
KM_STEP = f"x\n2026-12-09T01:15:45Z wrote /etc/modprobe.d/60-pft-kmod.conf (sha256 {KM_SHA}); backup: none\n{LIM_KM}\n"


def limits_case(steps, extra_env=None):
    d = tempfile.mkdtemp(dir=TMP)
    os.makedirs(os.path.join(d, "steps"))
    for name, body in steps.items():
        with open(os.path.join(d, "steps", name + ".log"), "w", encoding="utf-8") as fh:
            fh.write(body)
        if not (extra_env or {}).get("RB_TEST_NOSTART"):
            with open(
                os.path.join(d, "steps", name + ".start"), "w", encoding="utf-8"
            ) as fh:
                fh.write(f"{SINCE}\n")
    env = dict(
        os.environ,
        RB_TEST="1",
        RB_DOCKER=os.path.join(TMP, "rbdocker"),
        RB_AUDIT_LOGS=af,
        RB_AA_LIVE=same_aa,
        RB_SC_LIVE=same_sc,
        RB_KM_LIVE=km_live,
        RB_KMOD=os.path.join(TMP, "rbkmod"),
    )
    env.update(extra_env or {})
    p = subprocess.run(
        ["bash", SCRIPT, "limits", "--dir", d],
        capture_output=True,
        text=True,
        env=env,
        timeout=60,
        check=False,
        stdin=subprocess.DEVNULL,
    )
    return p.returncode, p.stdout + p.stderr


BOTH = {"342-aaapply": f"x\n{LIM_AA}\n", "344-scapply": f"{LIM_SC}\n"}
rc, out = limits_case(BOTH)
check(
    "drill limits: both limits confirmed on the live host -> exit 0",
    rc == 0
    and "AA_NESTED: CONFIRMED" in out
    and "CHECK FAIL" not in out
    and "2 SANDBOX_LIMIT" in out,
    (rc, out),
)
rc, out = limits_case({"140-kernwatch": "SANDBOX_LIMIT kernel-log: x (step rc 1)\n"})
check(
    "drill limits: kernel-log needs no live proof -> exit 0",
    rc == 0 and "1 SANDBOX_LIMIT" in out,
    (rc, out),
)
rc, out = limits_case({"304-kmod": KM_STEP})
check(
    "drill limits: kmod-container with the live bytes + live audit PASS -> exit 0",
    rc == 0 and "CHECK FAIL" not in out and "1 SANDBOX_LIMIT" in out and KM_SHA in out,
    (rc, out),
)
for name, steps, env, frag in (
    (
        "written bytes differ from the live file",
        {"304-kmod": KM_STEP.replace(KM_SHA, "0" * 64)},
        {},
        "kmod-container: sandbox wrote",
    ),
    (
        "no 'wrote' line in the step log",
        {"304-kmod": f"{LIM_KM}\n"},
        {},
        "kmod-container: sandbox wrote",
    ),
    (
        "live audit not PASS",
        {"304-kmod": KM_STEP},
        {"RB_STUB_KMOD_RC": "1"},
        "kmod-container: live",
    ),
):
    rc, out = limits_case(steps, env)
    check(
        f"drill limits: kmod-container, {name} -> exit 2",
        rc == 2 and "CHECK FAIL" in out and frag in out.split("CHECK FAIL", 1)[1],
        (rc, out),
    )
rc, out = limits_case({"010-base": "ok\n"})
check(
    "drill limits: no limit lines -> exit 0",
    rc == 0 and "0 SANDBOX_LIMIT" in out,
    (rc, out),
)
for name, env, frag in (
    ("a live denial", {"RB_AUDIT_LOGS": af2}, "DENIED only in the sandbox namespace"),
    (
        "live AppArmor profile bytes differ",
        {"RB_AA_LIVE": other},
        "apparmor-nested: live",
    ),
    (
        "live container not under pft-postfiatd",
        {"RB_STUB_AA": "docker-default"},
        "runs pft-postfiatd",
    ),
    ("live seccomp profile bytes differ", {"RB_SC_LIVE": other}, "kernel-audit: live"),
    (
        "live container without custom seccomp",
        {"RB_STUB_SECOPT": '["no-new-privileges:true"]'},
        "custom seccomp",
    ),
    (
        "no audit file readable",
        {"RB_AUDIT_LOGS": os.path.join(TMP, "nope*")},
        "DENIED only in the sandbox namespace",
    ),
):
    rc, out = limits_case(BOTH, env)
    check(
        f"drill limits: {name} -> exit 2",
        rc == 2 and "CHECK FAIL" in out and frag in out.split("CHECK FAIL", 1)[1],
        (rc, out),
    )
rc, out = limits_case(BOTH, {"RB_TEST_NOSTART": "1"})
check(
    "drill limits: apparmor-nested without a recorded step start -> exit 2",
    rc == 2 and "CHECK FAIL apparmor-nested: step start time recorded" in out,
    (rc, out),
)
rc, out = limits_case({"344-scapply": "SANDBOX_LIMIT made-up: x\n"})
check(
    "drill limits: unknown limit name -> exit 2",
    rc == 2 and "known limit name" in out,
    (rc, out),
)

# ---------- sandbox DNS: only the validating resolvers pft-resolvers apply verifies (dev run 2026-12-09) ----------
with open(os.path.join(REPO, "resolvers", "pft-resolvers.sh"), encoding="utf-8") as fh:
    _rs = re.findall(r'^RESOLVERS="([0-9. ]+)"', fh.read(), re.MULTILINE)
_ips = _rs[0].split() if _rs else []
check(
    "drill fw: RB_DNS source (resolvers/pft-resolvers.sh RESOLVERS) parses to 4 IPv4 addresses",
    len(_ips) == 4 and all(re.fullmatch(r"(\d{1,3}\.){3}\d{1,3}", x) for x in _ips),
    _ips,
)
_fw = _drill[
    _drill.find("fw_setup() {") : _drill.find("\n}\n", _drill.find("fw_setup() {"))
]
_fwd53 = [ln.strip() for ln in _fw.splitlines() if '"$CHAIN"' in ln and "53" in ln]
check(
    "drill fw: FORWARD port 53 only to each RB_DNS resolver /32 (udp + tcp), no open port-53 rule",
    "for r in $RB_DNS; do" in _fw
    and _fwd53
    == [
        '"$IPT" -A "$CHAIN" -i "$NET" ! -o "$NET" -d "$r/32" -p udp --dport 53 -j ACCEPT',
        '"$IPT" -A "$CHAIN" -i "$NET" ! -o "$NET" -d "$r/32" -p tcp --dport 53 -j ACCEPT',
    ]
    and _fw.find("for r in $RB_DNS") < _fw.find("--log-prefix"),
    _fwd53,
)
_p = subprocess.run(
    [
        "bash",
        "-c",
        'HERE="$1"; eval "$(grep "^RB_DNS=" "$2")"; echo "$RB_DNS"',
        "_",
        RB,
        SCRIPT,
    ],
    capture_output=True,
    text=True,
    check=False,
    timeout=10,
)
check(
    "drill fw: the script's RB_DNS line yields the same 4 resolvers",
    _p.stdout.split() == _ips,
    _p.stdout,
)

# ---------- dev 02 fixes ----------
# host_snapshot: rules inside fail2ban chains (its own bans) are not drill leftovers; the jumps into them are compared
SNAP = dict(
    FULL,
    chains={
        "f2b-sshd": ["-s 192.0.2.7/32 -j REJECT", "-j RETURN"],
        "INPUT": ["-j f2b-sshd"],
    },
)
_sp = tmpf("snap-state.json", json.dumps(SNAP))
_fn = _drill[
    _drill.find("host_snapshot() {") : _drill.find(
        "\n}\n", _drill.find("host_snapshot() {")
    )
    + 3
]
_p = subprocess.run(
    ["bash", "-c", _fn + "\nhost_snapshot"],
    capture_output=True,
    text=True,
    timeout=30,
    check=False,
    stdin=subprocess.DEVNULL,
    env=dict(
        os.environ,
        LXC=os.path.join(TMP, "lxc"),
        IPT=os.path.join(TMP, "iptables"),
        RB_STUB_STATE=_sp,
        RB_STUB_CALLS=tmpf("snap-calls.txt", ""),
    ),
)
_ipt = [ln for ln in _p.stdout.splitlines() if ln.startswith("ipt filter ")]
check(
    "drill: host_snapshot drops the rules inside fail2ban chains, keeps the INPUT jump into them (dev 02)",
    "ipt filter -A INPUT -j f2b-sshd" in _ipt
    and "ipt filter -A f2b-sshd -j RETURN" not in _ipt
    and not any("192.0.2.7" in ln for ln in _ipt)
    and len(_ipt) == 1,
    _ipt,
)
# monimages: the live images monupgrade applied, digest-pinned, after every rule-installing step
with open(
    os.path.join(REPO, "monupgrade", "logs", "09-run09.log"), encoding="utf-8"
) as fh:
    _run09 = fh.read()
_mi = real[idx("monimages")] if idx("monimages") >= 0 else {"cmd": "", "after": []}
_refs = [
    w.split("=", 1)[1]
    for w in _mi["cmd"].split()
    if w.startswith(("PROM_IMAGE=", "AM_IMAGE="))
]
check(
    "stack.list (repo): monimages re-runs run-stack.sh up on two digest-pinned refs whose digests are in monupgrade"
    " run 09, after every step that installs rules and before baseline",
    len(_refs) == 2
    and all("@sha256:" in r and r.split("@sha256:")[1] in _run09 for r in _refs)
    and "bash alerts/run-stack.sh up && docker tag " in _mi["cmd"]
    and all(
        idx(n) < idx("monimages") < idx("baseline")
        for n in ("alerts", "alertpath", "valwatch", "upstreamwatch")
    ),
    _mi,
)
# a digest pull leaves the image untagged: monimages tags each pinned digest with its own tag (dev 03)
_tags = [
    (_mi["cmd"].split()[i + 2], _mi["cmd"].split()[i + 3])
    for i, w in enumerate(_mi["cmd"].split())
    if w == "docker" and _mi["cmd"].split()[i + 1] == "tag"
]
check(
    "stack.list (repo): monimages tags both digest pulls REPO@DIGEST -> REPO:TAG after run-stack.sh up (dev 03)",
    len(_tags) == 2
    and sorted(
        f"{d.split('@')[0]}:{t.split(':')[1]}@{d.split('@')[1]}" for d, t in _tags
    )
    == sorted(_refs),
    _tags,
)
_s3 = _drill[_drill.find('echo "== 3. start + network"') : _drill.find('echo "== 4.')]
check(
    "drill: section 3 gives the sandbox the live DNS shape (DHCP DNS off, static nameserver) and checks it (dev 02)",
    "dhcp4-overrides: {use-dns: false}" in _s3
    and "netplan apply" in _s3
    and '[ "$ok" = 0 ]' in _s3.split("netplan apply", 1)[1]
    and 'check "sandbox eth0: static nameserver' in _s3,
    _s3[-400:],
)

# run 09: rb-manifest skips install.sh, so a unit's User= must be created by the step itself, before rb-manifest
# enables --now the unit
_users = []
for st in real:
    if (
        not st["cmd"].startswith(("rb-manifest ", "{ id -u "))
        or "rb-manifest " not in st["cmd"]
    ):
        continue
    _addon = st["cmd"].split("rb-manifest ", 1)[1].split()[0]
    for root, _d, files in os.walk(os.path.join(REPOD, _addon)):
        for f in files:
            if not f.endswith(".service"):
                continue
            with open(os.path.join(root, f), encoding="utf-8") as fh:
                for line in fh:
                    if line.startswith("User=") and line.strip() != "User=root":
                        _users.append((st["step"], line.strip()[5:], st["cmd"]))
check(
    "stack.list (repo): every rb-manifest step creates its units' User= before rb-manifest starts them (run 09)",
    _users
    and all(
        f"useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin {u};"
        in c.split("rb-manifest ", 1)[0]
        for _s, u, c in _users
    ),
    [(s, u) for s, u, _c in _users],
)
check(
    "stack.list (repo): histarchive requires the follower active with 0 restarts after rb-manifest (run 09)",
    idx("histarchive") >= 0
    and real[idx("histarchive")]["cmd"].endswith(
        "systemctl is-active pft-histarchive.service"
        ' && [ "$(systemctl show -p NRestarts --value pft-histarchive.service)" = 0 ]'
    ),
    real[idx("histarchive")]["cmd"][-120:] if idx("histarchive") >= 0 else "missing",
)
_s5c = _drill[
    _drill.find('echo "== 5c. sandbox unit health"') : _drill.find(
        'echo "== 6. diff sandbox vs live"'
    )
]
check(
    "drill: section 5c samples every service twice SETTLE s apart (Id/ActiveState/SubState/NRestarts), keeps the"
    " suspects' journals and fails on unithealth's exit code (run 10)",
    _drill.find('cmd_limits "$W"') < _drill.find("== 5c.") < _drill.find("== 6. diff")
    and "-p Id -p ActiveState -p SubState -p NRestarts" in _s5c
    and _s5c.find('> "$W/units-1.txt"')
    < _s5c.find('sleep "$SETTLE"')
    < _s5c.find('> "$W/units-2.txt"')
    and 'python3 "$LIB" suspects "$W/units-1.txt" "$W/units-2.txt"' in _s5c
    and 'sx journalctl -u "$u" -n 60 --no-pager --utc > "$W/steps/unit-$u.journal"'
    in _s5c
    and '--exceptions "$HERE/unithealth.list"' in _s5c
    and '--max-restarts "$MAX_RESTARTS"' in _s5c
    and "--follower 'pft-roundwatch@*'" in _s5c
    and "--follower 'pft-logship-dockerlog@*'" in _s5c
    and 'check "sandbox unit health: no unexcepted failed unit' in _s5c
    and '"${PIPESTATUS[0]}"' in _s5c
    and 'MAX_RESTARTS="${RB_MAX_RESTARTS:-10}"' in _drill
    and 'SETTLE="${RB_SETTLE:-120}"' in _drill,
    _s5c[-300:],
)


# unithealth grader (run 10): behaviour on synthetic samples, each control must flip the verdict
def _blk(u, active="active", sub="running", n=0):
    # NRestarts first, as systemctl show prints it (run 09 lesson)
    return f"NRestarts={n}\nId={u}\nActiveState={active}\nSubState={sub}\n"


def _samples(*blocks):
    return "\n".join(blocks)


_uh_exc = rl.parse_health_exceptions(
    "# c\npft-x.service | missing key file /etc/x/hmac\\.key | x key is paired with the sentry\n"
)
_jr_ok = {
    "pft-x.service": "Dec 09 12:00:00 h systemd[1]: Starting x...\nDec 09 12:00:00 h pft-x[1]: missing key file "
    "/etc/x/hmac.key\nDec 09 12:00:00 h systemd[1]: pft-x.service: Failed with result 'exit-code'.\n"
}
_jr_old = {
    "pft-x.service": "Dec 09 11:00:00 h systemd[1]: Starting x...\nDec 09 11:00:00 h pft-x[1]: missing key file "
    "/etc/x/hmac.key\nDec 09 12:00:00 h systemd[1]: Starting x...\nDec 09 12:00:00 h pft-x[2]: Failed at step "
    "NAMESPACE\n"
}


def _uh(first, second, jr, mx=10, fol=("pft-roundwatch@*",)):
    return {
        u: (v, d)
        for u, v, d in rl.unit_health(
            rl.parse_units(first), rl.parse_units(second), jr, _uh_exc, mx, fol
        )
    }


_f = _samples(_blk("pft-x.service", "failed", "failed"), _blk("ssh.service"))
r = _uh(_f, _f, _jr_ok)
check(
    "unithealth: failed unit with its listed signature in the last run -> excepted (reason printed)",
    r.get("pft-x.service", ("",))[0] == "excepted"
    and "paired with the sentry" in r["pft-x.service"][1],
    r,
)
r = _uh(_f, _f, _jr_old)
check(
    "unithealth: control - signature only in an EARLIER run (last run failed otherwise) -> bad",
    r.get("pft-x.service", ("",))[0] == "bad",
    r,
)
r = _uh(_f, _f, {})
check(
    "unithealth: control - failed unit without a journal -> bad",
    r.get("pft-x.service", ("",))[0] == "bad",
    r,
)
_f2 = _samples(_blk("pft-y.service", "failed", "failed"))
r = _uh(_f2, _f2, {"pft-y.service": _jr_ok["pft-x.service"]})
check(
    "unithealth: control - same signature on an unlisted unit -> bad",
    r.get("pft-y.service", ("",))[0] == "bad",
    r,
)
_ar = _samples(_blk("pft-z.service", "activating", "auto-restart", 3))
r = _uh(_ar, _ar, {})
check(
    "unithealth: auto-restart substate -> bad even with a low restart count",
    r.get("pft-z.service", ("",))[0] == "bad",
    r,
)
_r1 = _samples(_blk("pft-roundwatch@postfiatd.service", n=57))
_r2 = _samples(_blk("pft-roundwatch@postfiatd.service", n=58))
r = _uh(_r1, _r1, {})
check(
    "unithealth: container follower with 57 restarts, none while settled -> restarted (not bad)",
    r.get("pft-roundwatch@postfiatd.service", ("",))[0] == "restarted",
    r,
)
r = _uh(_r1, _r2, {})
check(
    "unithealth: control - follower restarted during the settle interval -> bad",
    r.get("pft-roundwatch@postfiatd.service", ("",))[0] == "bad"
    and "during the settle interval" in r["pft-roundwatch@postfiatd.service"][1],
    r,
)
_h = _samples(_blk("pft-histarchive.service", n=11))
r = _uh(_h, _h, {})
check(
    "unithealth: control - non-follower with 11 > 10 restarts (none while settled) -> bad",
    r.get("pft-histarchive.service", ("",))[0] == "bad",
    r,
)
_h10 = _samples(_blk("pft-histarchive.service", n=10))
r = _uh(_h10, _h10, {})
check(
    "unithealth: non-follower at exactly 10 restarts -> restarted (boundary)",
    r.get("pft-histarchive.service", ("",))[0] == "restarted",
    r,
)
check(
    "unithealth: healthy unit with 0 restarts is not listed",
    "ssh.service" not in _uh(_f, _f, _jr_ok),
)
check(
    "unithealth: parse_units reads Id per block although NRestarts prints first",
    rl.parse_units(_samples(_blk("a.service", n=4), _blk("b.service", n=0)))
    == {
        "a.service": {"active": "active", "sub": "running", "restarts": 4},
        "b.service": {"active": "active", "sub": "running", "restarts": 0},
    },
)
e = raises(rl.parse_health_exceptions, "pft-x.service | only two\n")
check("unithealth.list: a line without 3 fields refused", e and "UNIT_GLOB" in e, e)
e = raises(rl.parse_health_exceptions, "pft-x.service | ( | reason\n")
check("unithealth.list: a bad signature regex refused", e and "bad signature" in e, e)

# CLI end to end, exit codes
_d = tempfile.mkdtemp(prefix="rbuh-")
atexit.register(shutil.rmtree, _d, True)
with open(os.path.join(_d, "unit-pft-x.service.journal"), "w", encoding="utf-8") as fh:
    fh.write(_jr_ok["pft-x.service"])
_ex = tmpf(
    "uh.list",
    "pft-x.service | missing key file /etc/x/hmac\\.key | x key is paired with the sentry\n",
)
_s1 = tmpf("uh1.txt", _f)
_args = [
    "--exceptions",
    _ex,
    "--journals",
    _d,
    "--max-restarts",
    "10",
    "--follower",
    "pft-roundwatch@*",
]
rc, out, _ = run("unithealth", _s1, _s1, *_args)
check(
    "cli: unithealth exit 0 with one excepted unit, prints the verdict + UNITHEALTH line",
    rc == 0
    and "excepted   pft-x.service" in out
    and "UNITHEALTH: PASS (2 services, 0 bad, 1 excepted)" in out,
    out,
)
_s3 = tmpf(
    "uh3.txt",
    _samples(
        _blk("pft-x.service", "failed", "failed"), _blk("pft-histarchive.service", n=11)
    ),
)
rc, out, _ = run("unithealth", _s3, _s3, *_args)
check(
    "cli: control - unithealth exit 1 when one unit is bad",
    rc == 1
    and "bad        pft-histarchive.service: 11 restarts > 10" in out
    and "UNITHEALTH: FAIL" in out,
    out,
)
rc, out, _ = run("suspects", _s1, _s3)
check(
    "cli: suspects lists failed/restarted units of both samples, not healthy ones",
    rc == 0 and out.split() == ["pft-histarchive.service", "pft-x.service"],
    out,
)

# the repo's unithealth.list: parses, names exactly run 10's one-host units, no signature of a crash-loop class
_uhl = rl.parse_health_exceptions(rl._read(os.path.join(RB, "unithealth.list")))
check(
    "unithealth.list (repo): parses; exactly the 5 one-host units of run 10 (heartbeat, alertpath-push,"
    " backupwatch-pull/-replicate, kernwatch)",
    sorted(g for g, _r, _w in _uhl)
    == sorted(
        [
            "pft-heartbeat.service",
            "pft-alertpath-push.service",
            "pft-backupwatch-pull.service",
            "pft-backupwatch-replicate.service",
            "pft-kernwatch.service",
        ]
    ),
    [g for g, _r, _w in _uhl],
)
check(
    "unithealth.list (repo): no signature for the run 09/10 crash causes (217/USER, NAMESPACE)",
    not any(
        rx.search(t)
        for _g, rx, _w in _uhl
        for t in (
            "status=217/USER",
            "Failed at step NAMESPACE",
            "status=226/NAMESPACE",
            "Failed to determine user credentials",
        )
    ),
)
_rbl = rl._read(os.path.join(RB, "bin", "rb-limit"))
check(
    "unithealth.list (repo): kernwatch signature is part of rb-limit kernel-log's signature",
    any(g == "pft-kernwatch.service" and rx.pattern in _rbl for g, rx, _w in _uhl),
)
check(
    "stack.list (repo): backupwatch creates its state + textfile dirs before rb-manifest and runs one collect (run 10)",
    idx("backupwatch") >= 0
    and real[idx("backupwatch")]["cmd"]
    == "install -d -m 755 /var/lib/pft-exporter/textfile && install -d -m 700 /var/lib/pft-backupwatch"
    " && rb-manifest backupwatch && systemctl start pft-backupwatch.service",
    real[idx("backupwatch")]["cmd"] if idx("backupwatch") >= 0 else "missing",
)


# timer re-run before section 5c (24.04 run 10: pft-backfill's timer fired inside scapply's node re-create)
def _tblk(u, active, typ, trig, n=0):
    return f"NRestarts={n}\nId={u}\nActiveState={active}\nSubState={active}\nType={typ}\nTriggeredBy={trig}\n"


_t0 = _samples(
    _tblk("pft-backfill.service", "failed", "oneshot", "pft-backfill.timer"),
    _tblk("pft-a.service", "failed", "oneshot", "pft-a.timer pft-a-boot.timer"),
    _tblk("pft-key.service", "failed", "oneshot", ""),
    _tblk("pft-long.service", "failed", "simple", "pft-long.timer"),
    _tblk("pft-ok.service", "inactive", "oneshot", "pft-ok.timer"),
    _tblk("pft-sock.service", "failed", "oneshot", "pft-sock.socket"),
)
r = rl.rerun_candidates(rl.parse_units(_t0))
check(
    "rerun: failed timer-driven oneshots only (controls: no trigger, Type=simple, not failed, socket-triggered)",
    r == ["pft-a.service", "pft-backfill.service"],
    r,
)
check(
    "rerun: a sample without Type/TriggeredBy (the 5c samples) yields nothing to re-run",
    rl.rerun_candidates(rl.parse_units(_f)) == [],
)
rc, out, _ = run("rerun", tmpf("units-0.txt", _t0))
check(
    "cli: rerun SAMPLE prints the candidates one per line, exit 0",
    rc == 0 and out.split() == ["pft-a.service", "pft-backfill.service"],
    (rc, out),
)
rc, _, _ = run("rerun")
check("cli: rerun without a sample -> exit 3", rc == 3, rc)
_s5c = _drill[
    _drill.find('echo "== 5c. sandbox unit health"') : _drill.find(
        'echo "== 6. diff sandbox vs live"'
    )
]
check(
    "drill: section 5c waits for server_state full, samples Type/TriggeredBy, starts each rerun candidate once,"
    " all before the first unit sample (24.04 run 10)",
    0
    <= _s5c.find('until [ "$(sbx_state)" = full ]')
    < _s5c.find('sx bash -c "$show -p Type -p TriggeredBy" > "$W/units-0.txt"')
    < _s5c.find('python3 "$LIB" rerun "$W/units-0.txt"')
    < _s5c.find('sx bash -c "$show" > "$W/units-1.txt"')
    and 'sx systemctl start "$u"; rc_=$?' in _s5c
    and _s5c.find('sx systemctl start "$u"') < _s5c.find('python3 "$LIB" rerun'),
    _s5c[:400],
)

rc, _, _ = run("nope")
check("cli: unknown subcommand -> exit 3", rc == 3)

print(
    f"RESULT: {'PASS' if all(results) else 'FAIL'} ({len(results)} checks, {results.count(False)} failed)"
)
sys.exit(0 if all(results) else 1)
