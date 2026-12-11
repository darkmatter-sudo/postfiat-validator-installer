#!/usr/bin/env python3
"""Fixture tests for sysattr.py: every test builds a small /proc + cgroup tree per frame and replays it.

Run: python3 -I tests/test_sysattr.py [path/to/sysattr.py]   (default: ../sysattr.py; the mutation
harness passes a mutated copy). Prints one 'ok <name>' or 'FAIL <name>: <reason>' line per test and a
RESULT line; exit 0 only when every test passed.
"""

import importlib.util
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.abspath(
    sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "..", "sysattr.py")
)
WRAPPER = os.path.join(HERE, "..", "pft-sysattr.sh")
spec = importlib.util.spec_from_file_location("sysattr", TOOL)
sa = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sa)
CLK = sa.CLK


def w(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def frame(
    root,
    i,
    t,
    cpu,
    procs,
    cgroups,
    processes=1000,
    ctxt=0,
    net_rx=(0, 0),
    psi_us=0,
    tids=None,
):
    """cpu: dict of /proc/stat modes in ticks; procs: {pid: (comm, ppid, utime, stime, start, cgpath)};
    cgroups: {relpath: (user_usec, system_usec)}."""
    d = os.path.join(root, f"frame-{i:04d}")
    p, c = os.path.join(d, "proc"), os.path.join(d, "cgroup")
    w(os.path.join(p, "uptime"), f"{t:.2f} 0.00\n")
    vals = " ".join(str(cpu.get(m, 0)) for m in sa.CPU_MODES)
    w(
        os.path.join(p, "stat"),
        f"cpu  {vals} 0 0\ncpu0 {vals} 0 0\nctxt {ctxt}\nprocesses {processes}\n",
    )
    w(
        os.path.join(p, "softirqs"),
        f"          CPU0  CPU1\nNET_TX: 0 0\nNET_RX: {net_rx[0]} {net_rx[1]}\nTIMER: 9 9\n",
    )
    w(
        os.path.join(p, "pressure", "cpu"),
        f"some avg10=0.00 avg60=0.00 avg300=0.00 total={psi_us}\nfull avg10=0 total=0\n",
    )
    for pid, (comm, ppid, ut, st, start, cg) in procs.items():
        f = (
            [str(pid), f"({comm})", "S", str(ppid)]
            + ["0"] * 9
            + [str(ut), str(st)]
            + ["0"] * 6
            + [str(start)]
            + ["0"] * 30
        )
        w(os.path.join(p, str(pid), "stat"), " ".join(f) + "\n")
        w(os.path.join(p, str(pid), "cgroup"), f"0::{cg}\n")
        w(os.path.join(p, str(pid), "comm"), comm + "\n")
        for tid in (tids or {}).get(pid, [pid]):
            os.makedirs(os.path.join(p, str(pid), "task", str(tid)), exist_ok=True)
    w(os.path.join(c, "cgroup.controllers"), "cpu\n")
    for rel, (u, s) in cgroups.items():
        w(
            os.path.join(c, rel, "cpu.stat"),
            f"usage_usec {u + s}\nuser_usec {u}\nsystem_usec {s}\n",
        )
    return d


def replay(root, names=None):
    acc = sa.Acc(names or {})
    for d in sorted(os.listdir(root)):
        acc.add(
            sa.read_frame(
                os.path.join(root, d, "proc"),
                os.path.join(root, d, "cgroup"),
                names or {},
            )
        )
    return acc.report("test", 10, (0, 0), 15)


HOG = "/system.slice/hog.service"
BUSY = "/system.slice/busy.service"


def hog_fixture(root):
    # 10 s window. hog: +0.10 s user, +8.00 s system. busy: +20 s user, +0.50 s system (user-heavy decoy).
    # ksoftirqd: +1 s system. Host: system +11 s (1100 ticks), softirq +1 s, irq 0 -> kernel 12 s.
    p0 = {
        100: ("hog", 1, 10, 100, 50, HOG),
        200: ("busy", 1, 0, 0, 60, BUSY),
        9: ("ksoftirqd/0", 2, 0, 500, 1, "/"),
    }
    p1 = {
        100: ("hog", 1, 10 + 10, 100 + 800, 50, HOG),
        200: ("busy", 1, 2000, 50, 60, BUSY),
        9: ("ksoftirqd/0", 2, 0, 600, 1, "/"),
    }
    c0 = {
        "system.slice": (0, 0),
        "system.slice/hog.service": (0, 0),
        "system.slice/busy.service": (0, 0),
    }
    c1 = {
        "system.slice": (20_100_000, 8_500_000),
        "system.slice/hog.service": (100_000, 8_000_000),
        "system.slice/busy.service": (20_000_000, 500_000),
    }
    frame(
        root,
        0,
        100.0,
        {"user": 0, "system": 0, "softirq": 0, "idle": 0},
        p0,
        c0,
        net_rx=(10, 20),
        psi_us=1_000_000,
    )
    frame(
        root,
        1,
        110.0,
        {"user": 2010, "system": 1100, "softirq": 100, "idle": 790},
        p1,
        c1,
        processes=1050,
        ctxt=500,
        net_rx=(510, 1520),
        psi_us=3_000_000,
    )


TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


def near(a, b, msg):
    assert abs(a - b) < 1e-6, f"{msg}: got {a}, want {b}"


@test
def hog_ranks_first_control(tmp):
    """Synthetic-hog ranking control: the kernel-heavy process ranks #1, above a user-heavy decoy."""
    hog_fixture(tmp)
    r = replay(tmp)
    top = [t["comm"] for t in r["top_system"]]
    assert top == ["hog", "ksoftirqd/0", "busy"], f"ranking: got {top}"
    busy = next(p for p in r["processes"] if p["comm"] == "busy")
    hog = next(p for p in r["processes"] if p["comm"] == "hog")
    # control: the decoy has 200x the hog's user time, so a ranking on anything but system time fails here
    assert busy["user_s"] > 100 * hog["user_s"], (
        "control fixture lost its user-heavy decoy"
    )
    near(hog["system_share_pct"], 100.0 * 8.0 / 12.0, "hog share of kernel time")


@test
def self_pid_not_ranked(tmp):
    """The analyzer's own PID never appears as a contributor (run 01: python3 ranked TOP2 on itself)."""
    frames, out = os.path.join(tmp, "frames"), os.path.join(tmp, "r.json")
    hog_fixture(frames)
    with open(os.devnull, "w") as null:
        old, sys.stdout = sys.stdout, null
        try:
            rc = sa.main(["--replay", frames, "--exclude-pid", "100", "--json", out])
        finally:
            sys.stdout = old
    assert rc == 0, f"rc {rc}"
    with open(out) as f:
        r = json.load(f)
    top = [t["comm"] for t in r["top_system"]]
    assert top == ["ksoftirqd/0", "busy"], f"ranking with pid 100 excluded: got {top}"
    assert all(p["comm"] != "hog" for p in r["processes"]), (
        "excluded pid still in processes"
    )
    assert r["self"]["excluded_pids"] == [100], (
        f"excluded_pids {r['self']['excluded_pids']}"
    )
    # control: the same frames without the exclusion rank the hog first
    assert replay(frames)["top_system"][0]["comm"] == "hog", "control lost"


@test
def user_system_split_exact(tmp):
    """utime/stime come from fields 14/15 of /proc/PID/stat: split must be exact."""
    hog_fixture(tmp)
    r = replay(tmp)
    hog = next(p for p in r["processes"] if p["comm"] == "hog")
    near(hog["user_s"], 0.10, "split: hog user_s")
    near(hog["system_s"], 8.00, "split: hog system_s")
    u = next(x for x in r["units"] if x["unit"] == "hog.service")
    near(u["user_s"], 0.1, "split: unit user_s")
    near(u["system_s"], 8.0, "split: unit system_s")


@test
def host_rates_psi_softirq(tmp):
    hog_fixture(tmp)
    h = replay(tmp)["host"]
    near(h["kernel_seconds"], 12.0, "kernel seconds")
    near(h["sys_pct"], 100.0 * 1200 / 4000, "sys_pct")
    near(h["user_pct"], 100.0 * 2010 / 4000, "user_pct")
    near(h["psi_cpu_some_pct"], 20.0, "psi some pct")
    near(h["clones_per_second"], 5.0, "clones/s")
    near(h["softirq_per_second"]["NET_RX"], 200.0, "NET_RX/s summed over CPUs")


@test
def focus_docker_proxy_vs_postfiatd(tmp):
    dk = "/system.slice/docker-" + "a" * 64 + ".scope"
    p0 = {
        10: ("docker-proxy", 1, 0, 0, 5, "/system.slice/docker.service"),
        20: ("postfiatd", 1, 0, 0, 6, dk),
    }
    p1 = {
        10: ("docker-proxy", 1, 100, 300, 5, "/system.slice/docker.service"),
        20: ("postfiatd", 1, 900, 100, 6, dk),
    }
    frame(tmp, 0, 0.0, {}, p0, {})
    frame(tmp, 1, 10.0, {"system": 500, "user": 1000, "idle": 500}, p1, {})
    r = replay(tmp, {"a" * 64: "postfiatd-sentry"})
    f = r["focus"]
    near(f["docker-proxy"]["system_s"], 3.0, "docker-proxy system")
    near(f["postfiatd"]["system_s"], 1.0, "postfiatd system")
    near(f["docker_proxy_vs_postfiatd_system_pct"], 75.0, "proxy vs postfiatd")
    near(f["docker-proxy"]["system_share_pct"], 60.0, "proxy share of kernel")
    units = {p["comm"]: p["unit"] for p in r["processes"]}
    assert units["postfiatd"] == "docker:postfiatd-sentry", (
        f"container name map: {units['postfiatd']}"
    )


@test
def pid_reuse_is_a_new_process(tmp):
    """Same PID, new start time = a different process: its ticks count from 0, not as a negative delta."""
    p0 = {300: ("old", 1, 500, 500, 5, "/system.slice/a.service")}
    p1 = {300: ("new", 1, 20, 30, 900, "/system.slice/b.service")}
    frame(tmp, 0, 0.0, {}, p0, {})
    frame(tmp, 1, 10.0, {"system": 100}, p1, {})
    r = replay(tmp)
    new = next(p for p in r["processes"] if p["comm"] == "new")
    near(new["system_s"], 0.30, "reused pid system_s")
    assert all(p["system_s"] >= 0 for p in r["processes"]), (
        "negative delta for a reused pid"
    )
    assert r["spawns"]["processes"] == 1, f"spawns: {r['spawns']['processes']}"


@test
def exited_units_remainder(tmp):
    """system.slice usage not explained by live children = units that exited inside the interval."""
    c0 = {"system.slice": (0, 0), "system.slice/a.service": (0, 0)}
    c1 = {
        "system.slice": (1_000_000, 3_000_000),
        "system.slice/a.service": (500_000, 1_000_000),
    }
    frame(tmp, 0, 0.0, {}, {}, c0)
    frame(tmp, 1, 10.0, {"system": 100}, {}, c1)
    r = replay(tmp)
    ex = next(u for u in r["units"] if u["unit"] == "(exited system.slice units)")
    near(ex["system_s"], 2.0, "exited remainder system")
    near(ex["user_s"], 0.5, "exited remainder user")


@test
def comm_with_spaces_and_parens(tmp):
    text = "77 (a) b c) S 1 0 0 0 0 0 0 0 0 0 11 22 0 0 0 0 0 0 333 0 0\n"
    assert sa.parse_pid_stat(text) == ("a) b c", 1, 11, 22, 333), sa.parse_pid_stat(
        text
    )


@test
def unit_names(tmp):
    n = {"b" * 64: "pft-prometheus"}
    cases = {
        "/system.slice/system-pft\\x2dvalwatch.slice/pft-valwatch@x.service": "system-pft-valwatch.slice",
        "/system.slice/docker-" + "b" * 64 + ".scope": "docker:pft-prometheus",
        "/init.scope": "init.scope",
        "/": "kernel",
        "/user.slice/user-1000.slice/session-4.scope": "session-4.scope",
    }
    for cg, want in cases.items():
        got = sa.unit_of(cg, n)
        assert got == want, f"unit_of({cg}) = {got}, want {want}"


def cn_msg(what, data):
    ev = struct.pack("=IIQ", what, 0, 0) + data
    cn = struct.pack("=IIIIHH", sa.CN_IDX_PROC, sa.CN_VAL_PROC, 0, 0, len(ev), 0) + ev
    return struct.pack("=IHHII", 16 + len(cn), sa.NLMSG_DONE, 0, 0, 0) + cn


@test
def proc_connector_fork_thread_exec(tmp):
    """Parser + attribution: a process fork counts for the parent, a thread clone (pid != tgid) as a thread,
    an exec under the new comm and unit. Two forks vs one thread so swapping the two kinds is visible."""
    p = {100: ("hog", 1, 0, 0, 5, HOG), 101: ("awk", 100, 0, 0, 6, HOG)}
    d = frame(tmp, 0, 0.0, {}, p, {})
    buf = (
        cn_msg(sa.PROC_EVENT_FORK, struct.pack("=IIII", 100, 100, 101, 101))
        + cn_msg(sa.PROC_EVENT_FORK, struct.pack("=IIII", 100, 100, 102, 100))
        + cn_msg(sa.PROC_EVENT_FORK, struct.pack("=IIII", 100, 100, 103, 103))
        + cn_msg(sa.PROC_EVENT_EXEC, struct.pack("=II", 101, 101))
        + cn_msg(99, b"\0" * 16)
    )
    evs = list(sa.parse_cn(buf))
    assert evs == [
        ("fork", 100, 101, 101),
        ("fork", 100, 102, 100),
        ("fork", 100, 103, 103),
        ("exec", 101, 101),
    ], evs
    pe = sa.ProcEvents(os.path.join(d, "proc"), {})
    for e in evs:
        pe.handle(e)
    assert (pe.nforks, pe.nthreads, pe.nexecs) == (2, 1, 1), (
        pe.nforks,
        pe.nthreads,
        pe.nexecs,
    )
    assert pe.forks == {"hog.service/hog": 2}, f"fork attribution: {pe.forks}"
    assert pe.threads == {"hog.service/hog": 1}, f"thread attribution: {pe.threads}"
    assert pe.execs == {"hog.service/awk": 1}, f"exec attribution: {pe.execs}"


@test
def textfile_format(tmp):
    hog_fixture(tmp)
    r = replay(tmp)
    r["processes"].append(
        {"comm": 'we"ird\\', "unit": "x", "system_s": 0.0, "user_s": 0.0}
    )
    text = sa.metrics(r, 1_700_000_000)
    line_re = re.compile(
        r'^pft_sysattr_[a-z_]+(\{([a-z]+="([^"\\]|\\.)*",?)+\})? -?[0-9.e+-]+$'
    )
    names = set()
    for line in text.splitlines():
        if line.startswith("# "):
            continue
        assert line_re.match(line), f"bad metric line: {line}"
        names.add(line.split("{")[0].split(" ")[0])
    for want in (
        "pft_sysattr_host_sys_ratio",
        "pft_sysattr_cpu_pressure_some_ratio",
        "pft_sysattr_last_run_timestamp_seconds",
    ):
        assert want in names, f"missing {want}"
    assert (
        'pft_sysattr_process_system_seconds{comm="hog",unit="hog.service"} 8.00' in text
    ), "hog metric"


@test
def wrapper_replay_and_usage(tmp):
    hog_fixture(tmp)
    env = dict(os.environ, SYSATTR_PY=TOOL, DOCKER="/nonexistent-docker")
    out = os.path.join(tmp, "m.prom")
    cp = subprocess.run(
        ["bash", WRAPPER, "--replay", tmp, "--label", "fx", "--textfile", out],
        check=False,
        capture_output=True,
        text=True,
        env=env,
    )
    assert cp.returncode == 0, f"wrapper rc {cp.returncode}: {cp.stderr}"
    assert "TOP1 hog [hog.service] system_s=8.00 user_s=0.10" in cp.stdout, cp.stdout[
        :400
    ]
    assert os.path.exists(out), "textfile not written"
    bad = subprocess.run(
        ["bash", WRAPPER, "--bogus"],
        check=False,
        capture_output=True,
        text=True,
        env=env,
    )
    assert bad.returncode == 3, f"usage rc {bad.returncode}"
    bad = subprocess.run(
        ["bash", WRAPPER, "--duration", "1", "--interval", "5"],
        check=False,
        capture_output=True,
        text=True,
        env=env,
    )
    assert bad.returncode == 3, f"interval>duration rc {bad.returncode}"


def main():
    base = os.environ.get("TMPDIR") or os.path.expanduser("~/.cache")
    os.makedirs(base, exist_ok=True)
    failed = 0
    for fn in TESTS:
        tmp = tempfile.mkdtemp(prefix="sysattr-test-", dir=base)
        try:
            fn(tmp)
            print(f"ok {fn.__name__}")
        except Exception as e:  # noqa: BLE001 - every failure is reported with its reason
            failed += 1
            kind = "" if isinstance(e, AssertionError) else type(e).__name__ + ": "
            print(f"FAIL {fn.__name__}: {kind}{e}")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    print(f"RESULT {len(TESTS) - failed}/{len(TESTS)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
