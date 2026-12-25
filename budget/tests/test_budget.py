#!/usr/bin/env python3
"""Tests for pft-budget (budget.py + pft-budget.sh) against a fake cgroup v2 tree and stub systemctl / pft-maint.

Run: TMPDIR=$HOME/.cache python3 -m pytest -q budget/tests   (or python3 -m unittest discover budget/tests)
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
BUD = os.path.dirname(HERE)
sys.path.insert(0, BUD)
import budget

MIB = budget.MIB
SH = os.path.join(BUD, "pft-budget.sh")
HELPER = os.path.join(BUD, "budget.py")

# stub systemctl: `show U -p PROPS` -> STUB/show-U; `show U -p MemoryMax --value` -> MemoryMax of the newest drop-in
# under DROPIN_ROOT/U.d (else STUB/memmax-U, else infinity); `daemon-reload` -> rc STUB/reload-rc (0). Every call
# is appended to STUB/calls.
SYSTEMCTL_STUB = r"""#!/usr/bin/env python3
import os, sys
stub = os.environ["STUB"]
with open(os.path.join(stub, "calls"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
a = sys.argv[1:]
if a[:1] == ["daemon-reload"]:
    p = os.path.join(stub, "reload-rc")
    sys.exit(int(open(p).read()) if os.path.exists(p) else 0)
if a[:1] == ["show"] and a[2:] == ["-p", "MemoryMax", "--value"]:
    p = os.path.join(stub, "force-memmax-" + a[1])
    if os.path.exists(p):
        print(open(p).read().strip())
        sys.exit(0)
    d = os.path.join(os.environ["PFT_BUD_DROPIN_ROOT"], a[1] + ".d")
    val = None
    if os.path.isdir(d):
        for n in sorted(os.listdir(d)):
            for line in open(os.path.join(d, n)):
                if line.startswith("MemoryMax="):
                    val = line.split("=", 1)[1].strip()
    if val is None:
        p = os.path.join(stub, "memmax-" + a[1])
        val = open(p).read().strip() if os.path.exists(p) else "infinity"
    print(val)
    sys.exit(0)
if a[:1] == ["show"]:
    p = os.path.join(stub, "show-" + a[1])
    if os.path.exists(p):
        sys.stdout.write(open(p).read())
        sys.exit(0)
    sys.exit(1)
sys.exit(2)
"""
# stub journalctl: prints STUB/journal.jsonl unfiltered (journal_result must drop other units/invocations itself),
# sleeps STUB/journal-sleep seconds first if present; every call's args are appended to STUB/jcalls.
JOURNALCTL_STUB = r"""#!/usr/bin/env python3
import os, sys, time
stub = os.environ["STUB"]
with open(os.path.join(stub, "jcalls"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
p = os.path.join(stub, "journal-sleep")
if os.path.exists(p):
    time.sleep(float(open(p).read()))
p = os.path.join(stub, "journal.jsonl")
if os.path.exists(p):
    sys.stdout.write(open(p).read())
"""
MAINT_STUB = """#!/bin/sh
echo "$*" >> "$STUB/maint-calls"
[ -f "$STUB/maint-active" ]
"""


def mkcg(
    root,
    unit,
    current=10 * MIB,
    anon=8 * MIB,
    file_=2 * MIB,
    cpu=1000,
    rbytes=(100,),
    wbytes=(50,),
    oom=0,
    mem_max="max",
    mem_high="max",
    inv="aaaa",
):
    d = os.path.join(root, unit)
    os.makedirs(d, exist_ok=True)
    files = {
        "memory.current": f"{current}\n",
        "memory.stat": f"anon {anon}\nfile {file_}\nkernel_stack 0\npagetables 4096\npercpu 0\nsock 0\nshmem 0\n"
        "slab_reclaimable 9999\nslab_unreclaimable 0\n",
        "cpu.stat": f"usage_usec {cpu}\nuser_usec 1\nsystem_usec 1\n",
        "io.stat": "".join(
            f"8:{i} rbytes={r} wbytes={w} rios=1 wios=1\n" for i, (r, w) in enumerate(zip(rbytes, wbytes))
        ),
        "memory.events": f"low 0\nhigh 0\nmax 0\noom 0\noom_kill {oom}\n",
        "memory.max": f"{mem_max}\n",
        "memory.high": f"{mem_high}\n",
        "inv": inv,  # read by the patched invocation_id below (xattrs need root)
    }
    for k, v in files.items():
        with open(os.path.join(d, k), "w") as f:
            f.write(v)
    return d


def rec(unit, t, peak, cap=512 * MIB, kind="final", inv=None, oom=0, result="success", host="validator", runtime=10):
    return {
        "v": 1, "kind": kind, "host": host, "unit": unit, "inv": inv or f"{unit}-{t}", "t_first": t - runtime,
        "t_last": t, "samples": 5, "from_start": True, "peak_bytes": peak + MIB, "peak_unrecl_bytes": peak,
        "cpu_sec": 1.0, "io_read_bytes": 1, "io_write_bytes": 2, "oom_kills": oom, "mem_max": cap, "mem_high": None,
        "result": result, "exit_status": 0, "runtime_sec": runtime,
    }  # fmt: skip


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="budget-test-")
        self.cg = os.path.join(self.tmp, "cg")
        self.data = os.path.join(self.tmp, "data")
        self.stub = os.path.join(self.tmp, "stub")
        self.dropins = os.path.join(self.tmp, "etc")
        self.textdir = os.path.join(self.tmp, "text")
        for d in (self.cg, self.data, self.stub, self.dropins, self.textdir):
            os.makedirs(d)
        self.systemctl = os.path.join(self.stub, "systemctl")
        self.maint = os.path.join(self.stub, "pft-maint")
        self.journalctl = os.path.join(self.stub, "journalctl")
        for path, body in (
            (self.systemctl, SYSTEMCTL_STUB),
            (self.maint, MAINT_STUB),
            (self.journalctl, JOURNALCTL_STUB),
        ):
            with open(path, "w") as f:
                f.write(body)
            os.chmod(path, 0o755)
        self.env = {
            "STUB": self.stub,
            "PFT_BUD_CGROUP_ROOT": self.cg,
            "PFT_BUD_DATA_DIR": self.data,
            "PFT_BUD_DROPIN_ROOT": self.dropins,
            "PFT_BUD_SYSTEMCTL": self.systemctl,
            "PFT_BUD_JOURNALCTL": self.journalctl,
            "PFT_BUD_MAINT": self.maint,
            "PFT_BUD_HOST": "validator",
        }
        self.saved = {k: os.environ.get(k) for k in self.env}
        os.environ.update(self.env)
        self.conf = budget.load_conf("/nonexistent")
        self._inv = budget.invocation_id
        budget.invocation_id = lambda unit, p: open(os.path.join(p, "inv")).read()

    def tearDown(self):
        budget.invocation_id = self._inv
        for k, v in self.saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.tmp)

    def calls(self, name="calls"):
        p = os.path.join(self.stub, name)
        return open(p).read().splitlines() if os.path.exists(p) else []

    def records(self):
        p = os.path.join(self.data, "samples.jsonl")
        return [json.loads(x) for x in open(p)] if os.path.exists(p) else []

    def show(self, unit, inv, result="success", status=0, start=1_000_000, end=3_500_000):
        with open(os.path.join(self.stub, "show-" + unit), "w") as f:
            f.write(
                f"InvocationID={inv}\nResult={result}\nExecMainStatus={status}\n"
                f"ExecMainStartTimestampMonotonic={start}\nExecMainExitTimestampMonotonic={end}\n"
            )


class TestCgroup(Base):
    def test_scan_only_pft_services(self):
        for u in ("pft-a.service", "pft-b@x.service", "docker.service", "pft-c.scope", "postfiatd.service"):
            mkcg(self.cg, u)
        os.makedirs(os.path.join(self.cg, "pft-file.service.d"))
        open(os.path.join(self.cg, "pft-plain.service"), "w").close()  # a file, not a cgroup dir
        self.assertEqual(sorted(budget.scan(self.conf)), ["pft-a.service", "pft-b@x.service"])

    def test_read_cgroup_fields(self):
        d = mkcg(self.cg, "pft-a.service", current=50 * MIB, anon=30 * MIB, file_=20 * MIB, cpu=2_500_000,
                 rbytes=(100, 200), wbytes=(5, 7), oom=2, mem_max=str(512 * MIB))  # fmt: skip
        s = budget.read_cgroup(d)
        self.assertEqual(s["current"], 50 * MIB)
        self.assertEqual(s["unrecl"], 30 * MIB + 4096)  # anon + pagetables; file and slab_reclaimable excluded
        self.assertEqual((s["io_read"], s["io_write"]), (300, 12))
        self.assertEqual(s["cpu_usec"], 2_500_000)
        self.assertEqual(s["oom_kill"], 2)
        self.assertEqual(s["mem_max"], 512 * MIB)
        self.assertIsNone(s["mem_high"])

    def test_read_vanished_cgroup_is_none(self):
        d = mkcg(self.cg, "pft-a.service")
        os.remove(os.path.join(d, "memory.events"))
        self.assertIsNone(budget.read_cgroup(d))

    def test_read_cgroup_dead_files_is_none(self):
        # ENODEV: the cgroup dir is still listed but its files are dead (teardown race, sentry 2026-11-18)
        d = mkcg(self.cg, "pft-a.service")
        real = budget._read

        def dead(path, errno_=19):
            if path.endswith("cpu.stat"):
                raise OSError(errno_, "No such device")
            return real(path)

        budget._read = dead
        try:
            self.assertIsNone(budget.read_cgroup(d))
            budget._read = lambda path: dead(path, 13)  # any other error still surfaces
            with self.assertRaises(PermissionError):
                budget.read_cgroup(d)
        finally:
            budget._read = real

    def test_tick_skips_a_dead_cgroup(self):
        mkcg(self.cg, "pft-a.service")
        mkcg(self.cg, "pft-b.service")
        real = budget._read

        def dead_a(path):
            if "pft-a" in path and path.endswith("cpu.stat"):
                raise OSError(19, "No such device")
            return real(path)

        budget._read = dead_a
        try:
            tr = budget.Tracker(self.conf, clock=lambda: 1000.0)
            tr.tick()
        finally:
            budget._read = real
        self.assertEqual(sorted(tr.open), ["pft-b.service"])

    def test_missing_root_is_conf_error(self):
        os.environ["PFT_BUD_CGROUP_ROOT"] = os.path.join(self.tmp, "nope")
        with self.assertRaises(budget.ConfError):
            budget.scan(budget.load_conf("/nonexistent"))


class TestTracker(Base):
    def tracker(self, times):
        it = iter(times)
        return budget.Tracker(self.conf, clock=lambda: next(it))

    def test_lifecycle_peak_and_result(self):
        mkcg(self.cg, "pft-old.service", inv="old1")
        tr = self.tracker([100, 101, 102, 103, 104])
        self.assertEqual(tr.tick(), [])
        mkcg(self.cg, "pft-new.service", current=20 * MIB, anon=10 * MIB, inv="new1")
        tr.tick()
        mkcg(self.cg, "pft-new.service", current=90 * MIB, anon=70 * MIB, cpu=4_000_000, inv="new1")
        tr.tick()
        mkcg(self.cg, "pft-new.service", current=40 * MIB, anon=30 * MIB, cpu=5_000_000, oom=0, inv="new1")
        tr.tick()  # a lower sample after the peak must not replace it
        shutil.rmtree(os.path.join(self.cg, "pft-new.service"))
        self.show("pft-new.service", "new1", start=1_000_000, end=3_500_000)
        out = tr.tick()
        self.assertEqual(len(out), 1)
        r = out[0]
        self.assertEqual((r["kind"], r["unit"], r["inv"], r["host"]), ("final", "pft-new.service", "new1", "validator"))
        self.assertTrue(r["from_start"])
        self.assertEqual(r["peak_bytes"], 90 * MIB)
        self.assertEqual(r["peak_unrecl_bytes"], 70 * MIB + 4096)
        self.assertEqual(r["samples"], 3)
        self.assertEqual(r["cpu_sec"], 5.0)
        self.assertEqual((r["result"], r["exit_status"], r["runtime_sec"]), ("success", 0, 2.5))
        self.assertEqual(self.records(), out)
        tr2 = self.tracker([200])
        tr2.tick()
        self.assertFalse(tr2.open["pft-old.service"]["from_start"])  # running before the sampler: partial

    def test_result_of_other_invocation_is_ignored(self):
        tr = self.tracker([1, 2, 3, 18])
        tr.tick()
        mkcg(self.cg, "pft-a.service", inv="run1")
        tr.tick()
        shutil.rmtree(os.path.join(self.cg, "pft-a.service"))
        self.show("pft-a.service", "run2", result="exit-code", status=1)
        self.assertEqual(tr.tick(), [])  # not run1's Result, journal has nothing yet: queued, no record
        r = tr.tick()[0]  # 15 s (JOURNAL_WAIT_SEC) after the cgroup went away
        self.assertEqual((r["result"], r["result_source"]), ("unknown", "none"))
        self.assertIsNone(r["exit_status"])
        self.assertEqual(r["runtime_sec"], 0.0)  # sampled span (one sample) when systemd's run is not ours

    def test_oom_kill_result_counts_as_oom(self):
        tr = self.tracker([1, 2, 3])
        tr.tick()
        mkcg(self.cg, "pft-a.service", inv="run1")
        tr.tick()
        shutil.rmtree(os.path.join(self.cg, "pft-a.service"))
        self.show("pft-a.service", "run1", result="oom-kill", status=9)
        r = tr.tick()[0]
        self.assertEqual((r["result"], r["oom_kills"]), ("oom-kill", 1))

    def test_new_invocation_while_present_finalizes_old(self):
        os.environ["PFT_BUD_INV_CHECK_SEC"] = "1"
        self.conf = budget.load_conf("/nonexistent")
        os.environ.pop("PFT_BUD_INV_CHECK_SEC")
        tr = self.tracker([1, 2, 3])
        tr.tick()
        mkcg(self.cg, "pft-a.service", current=30 * MIB, inv="run1")
        tr.tick()
        mkcg(self.cg, "pft-a.service", current=5 * MIB, inv="run2")
        self.show("pft-a.service", "run1", result="success")
        out = tr.tick()
        self.assertEqual([(r["inv"], r["peak_bytes"]) for r in out], [("run1", 30 * MIB)])
        self.assertEqual(tr.open["pft-a.service"]["peak"], 5 * MIB)

    def test_running_checkpoint(self):
        os.environ["PFT_BUD_CHECKPOINT_SEC"] = "60"
        conf = budget.load_conf("/nonexistent")
        mkcg(self.cg, "pft-a.service", inv="long")
        it = iter([0, 30, 61, 90, 122])
        tr = budget.Tracker(conf, clock=lambda: next(it))
        kinds = [[r["kind"] for r in tr.tick()] for _ in range(5)]
        self.assertEqual(kinds, [[], [], ["running"], [], ["running"]])
        os.environ.pop("PFT_BUD_CHECKPOINT_SEC")

    def test_flush_writes_running(self):
        mkcg(self.cg, "pft-a.service", inv="x")
        tr = self.tracker([5])
        tr.tick()
        self.assertEqual([r["kind"] for r in tr.flush()], ["running"])


FIX = os.path.join(HERE, "fixtures")
# expected outcome per budgetfx unit kind in the captured fixtures (drill/journal-fixtures.sh, log 21)
FIX_EXPECT = {"ok": ("success", 0), "exit": ("exit-code", 3), "signal": ("signal", 9), "oom": ("oom-kill", 9)}
REAL_INV = "0123456789abcdef0123456789abcdef"


def fixture_runs(host):
    """[(unit, inv, expected (result, exit_status))] of one host's captured journal fixture, in journal order."""
    runs = []
    for line in open(os.path.join(FIX, f"journal-{host}.jsonl")):
        e = json.loads(line)
        key = (e["UNIT"], e["INVOCATION_ID"])
        if key not in [r[:2] for r in runs]:
            runs.append(key)
    out, twice = [], 0
    for unit, inv in runs:
        if unit == "pft-imagescan-heal.service":
            exp = ("success", 0)
        elif unit.startswith("budgetfx-twice-"):
            exp = [("exit-code", 1), ("success", 0)][twice]  # first run exit 1, second exit 0 (same unit name)
            twice += 1
        else:
            exp = FIX_EXPECT[unit.split("-")[1]]
        out.append((unit, inv, exp))
    return out


class TestJournal(Base):
    def use(self, *hosts, lines=None):
        with open(os.path.join(self.stub, "journal.jsonl"), "w") as f:
            for h in hosts:
                f.write(open(os.path.join(FIX, f"journal-{h}.jsonl")).read())
            for e in lines or ():
                f.write(json.dumps(e) + "\n")

    def jr(self, unit, inv):
        return budget.journal_result(unit, inv, 1000, 2000, self.conf)

    def test_fixtures_both_hosts_every_outcome(self):
        self.use("validator", "sentry")  # both files at once: every lookup must pick only its own unit + invocation
        seen = set()
        for host in ("validator", "sentry"):
            runs = fixture_runs(host)
            self.assertEqual(len(runs), 7, host)  # ok exit signal oom twice x2 heal
            for unit, inv, (result, status) in runs:
                self.assertEqual(self.jr(unit, inv), {"result": result, "exit_status": status}, (host, unit))
                seen.add(result)
        self.assertEqual(seen, {"success", "exit-code", "signal", "oom-kill"})

    def test_restart_isolation_same_unit_two_invocations(self):
        self.use("sentry")
        twice = [r for r in fixture_runs("sentry") if r[0].startswith("budgetfx-twice-")]
        (u, inv1, _), (_, inv2, _) = twice
        self.assertEqual(self.jr(u, inv1), {"result": "exit-code", "exit_status": 1})
        self.assertEqual(self.jr(u, inv2), {"result": "success", "exit_status": 0})

    def test_wrong_invocation_or_unit(self):
        self.use("validator")
        unit, inv, _ = fixture_runs("validator")[1]
        self.assertEqual(self.jr(unit, REAL_INV), {})
        self.assertEqual(self.jr("pft-other.service", inv), {})

    def test_ino_fallback_id_never_queries(self):
        self.use("validator")
        self.assertEqual(self.jr("pft-a.service", "ino-12345"), {})
        self.assertEqual(self.jr("pft-a.service", REAL_INV.upper()), {})
        self.assertEqual(self.calls("jcalls"), [])

    def test_query_is_bounded_and_trusted(self):
        self.use("validator")
        self.jr("pft-a.service", REAL_INV)
        (call,) = self.calls("jcalls")
        a = call.split()
        for want in ("_PID=1", "UNIT=pft-a.service", f"INVOCATION_ID={REAL_INV}", "--since=@1000", "--until=@2000"):
            self.assertIn(want, a)
        self.assertEqual(a[a.index("-n") + 1], "50")

    def test_timeout_and_missing_journalctl(self):
        self.use("validator")
        unit, inv, _ = fixture_runs("validator")[0]
        with open(os.path.join(self.stub, "journal-sleep"), "w") as f:
            f.write("3")
        os.environ["PFT_BUD_JOURNAL_TIMEOUT"] = "1"
        try:
            conf = budget.load_conf("/nonexistent")
        finally:
            os.environ.pop("PFT_BUD_JOURNAL_TIMEOUT")
        self.assertEqual(budget.journal_result(unit, inv, 0, 1, conf), {})
        os.remove(os.path.join(self.stub, "journal-sleep"))
        self.assertEqual(budget.journal_result(unit, inv, 0, 1, conf)["result"], "success")  # control
        os.environ["PFT_BUD_JOURNALCTL"] = os.path.join(self.stub, "nope")
        self.assertEqual(budget.journal_result(unit, inv, 0, 1, conf), {})

    def exit_entries(self, unit="pft-a.service", inv=REAL_INV):
        b = {"UNIT": unit, "INVOCATION_ID": inv}
        return [
            dict(b, MESSAGE_ID=budget.MSG_PROCESS_EXIT, MESSAGE=f"{unit}: Main process exited, code=exited, "
                 "status=4/NOPERMISSION", EXIT_CODE="exited", EXIT_STATUS="4"),
            dict(b, MESSAGE_ID=budget.MSG_UNIT_FAILURE, MESSAGE=f"{unit}: Failed with result 'exit-code'.",
                 UNIT_RESULT="exit-code"),
        ]  # fmt: skip

    def test_process_exit_without_final_entry_is_not_a_result(self):
        self.use(lines=self.exit_entries()[:1])
        self.assertEqual(self.jr("pft-a.service", REAL_INV), {})
        self.use(lines=self.exit_entries())
        self.assertEqual(self.jr("pft-a.service", REAL_INV), {"result": "exit-code", "exit_status": 4})

    def test_main_exit_beats_control_process_exit(self):
        ctl = dict(self.exit_entries()[0], MESSAGE="pft-a.service: Control process exited, code=exited, status=2",
                   EXIT_STATUS="2")  # fmt: skip
        self.use(lines=[self.exit_entries()[0], ctl, self.exit_entries()[1]])
        self.assertEqual(self.jr("pft-a.service", REAL_INV)["exit_status"], 4)
        self.use(lines=[ctl, self.exit_entries()[1]])  # only a control process exit: that is the status
        self.assertEqual(self.jr("pft-a.service", REAL_INV)["exit_status"], 2)

    def test_bad_unit_result_is_ignored(self):
        bad = dict(self.exit_entries()[1], UNIT_RESULT="Exit Code; rm")
        self.use(lines=[bad])
        self.assertEqual(self.jr("pft-a.service", REAL_INV), {})

    def test_max_lines_both_sides(self):
        lines = self.exit_entries()  # the result entry is line 2
        self.use(lines=lines)
        for n, want in (("1", {}), ("2", {"result": "exit-code", "exit_status": 4})):
            os.environ["PFT_BUD_JOURNAL_MAX_LINES"] = n
            try:
                conf = budget.load_conf("/nonexistent")
            finally:
                os.environ.pop("PFT_BUD_JOURNAL_MAX_LINES")
            self.assertEqual(budget.journal_result("pft-a.service", REAL_INV, 0, 1, conf), want, n)

    def test_garbage_lines_are_skipped(self):
        with open(os.path.join(self.stub, "journal.jsonl"), "w") as f:
            f.write("not json\n[1, 2]\n" + "".join(json.dumps(e) + "\n" for e in self.exit_entries()))
        self.assertEqual(self.jr("pft-a.service", REAL_INV)["result"], "exit-code")


class TestTrackerJournal(Base):
    """The sampler path: on-demand/transient runs that systemd unloaded (InvocationID cleared, as on the hosts)."""

    def tracker(self, times):
        it = iter(times)
        return budget.Tracker(self.conf, clock=lambda: next(it))

    def run_and_vanish(self, tr, unit, inv):
        tr.tick()
        mkcg(self.cg, unit, inv=inv)
        tr.tick()
        shutil.rmtree(os.path.join(self.cg, unit))
        self.show(unit, "", result="success", status=0)  # unloaded unit: empty InvocationID, default Result

    def test_unloaded_heal_success_from_journal_both_hosts(self):
        self.use_fixtures()
        for host in ("validator", "sentry"):
            unit, inv, _ = next(r for r in fixture_runs(host) if r[0] == "pft-imagescan-heal.service")
            shutil.rmtree(self.data)
            tr = self.tracker([1, 2, 3])
            self.run_and_vanish(tr, unit, inv)
            (r,) = tr.tick()
            self.assertEqual((r["result"], r["result_source"], r["exit_status"]), ("success", "journal", 0), host)
            self.assertEqual(r["v"], 2)

    def test_transient_failures_from_journal(self):
        self.use_fixtures(rename=True)
        for host in ("validator", "sentry"):
            for unit, inv, (result, status) in fixture_runs(host):
                if unit.startswith("pft-"):
                    continue
                unit = "pft-" + unit  # budgetfx-* were captured outside UNIT_GLOB; sampled here as pft-budgetfx-*
                tr = self.tracker([1, 2, 3])
                self.run_and_vanish(tr, unit, inv)
                (r,) = tr.tick()
                self.assertEqual((r["result"], r["exit_status"], r["result_source"]), (result, status, "journal"))
                if result == "oom-kill":
                    self.assertEqual(r["oom_kills"], 1)

    def use_fixtures(self, rename=False):
        with open(os.path.join(self.stub, "journal.jsonl"), "w") as f:
            for h in ("validator", "sentry"):
                text = open(os.path.join(FIX, f"journal-{h}.jsonl")).read()
                f.write(text.replace('"budgetfx-', '"pft-budgetfx-') if rename else text)

    def test_systemctl_first_journal_not_asked(self):
        tr = self.tracker([1, 2, 3])
        tr.tick()
        mkcg(self.cg, "pft-a.service", inv=REAL_INV)
        tr.tick()
        shutil.rmtree(os.path.join(self.cg, "pft-a.service"))
        self.show("pft-a.service", REAL_INV, result="exit-code", status=2)
        (r,) = tr.tick()
        self.assertEqual((r["result"], r["exit_status"], r["result_source"]), ("exit-code", 2, "systemctl"))
        self.assertEqual(self.calls("jcalls"), [])

    def test_wait_boundary_then_unknown(self):
        tr = self.tracker([1, 2, 3, 17, 18])
        self.run_and_vanish(tr, "pft-a.service", REAL_INV)
        self.assertEqual(tr.tick(), [])  # t=3: gone, nothing in the journal yet
        self.assertEqual(tr.tick(), [])  # t=17: 14 s < JOURNAL_WAIT_SEC 15: still waiting
        (r,) = tr.tick()  # t=18: 15 s: give up
        self.assertEqual(
            (r["kind"], r["result"], r["result_source"], r["exit_status"]), ("final", "unknown", "none", None)
        )
        self.assertEqual(len(self.calls("jcalls")), 3)

    def test_late_journal_entry_resolves_pending(self):
        tr = self.tracker([1, 2, 3, 4])
        self.run_and_vanish(tr, "pft-a.service", REAL_INV)
        self.assertEqual(tr.tick(), [])
        with open(os.path.join(self.stub, "journal.jsonl"), "w") as f:
            f.write("".join(json.dumps(e) + "\n" for e in TestJournal.exit_entries(None)))
        (r,) = tr.tick()
        self.assertEqual((r["result"], r["exit_status"], r["result_source"]), ("exit-code", 4, "journal"))
        self.assertEqual(tr.pending, [])

    def test_restart_kept_cgroup_old_run_gets_own_result(self):
        os.environ["PFT_BUD_INV_CHECK_SEC"] = "1"
        self.conf = budget.load_conf("/nonexistent")
        os.environ.pop("PFT_BUD_INV_CHECK_SEC")
        self.use_fixtures()
        (u, inv1, _), (_, inv2, _) = [r for r in fixture_runs("validator") if r[0].startswith("budgetfx-twice-")]
        unit = "pft-twice.service"  # same entries under a sampled name
        with open(os.path.join(self.stub, "journal.jsonl")) as f:
            text = f.read().replace(u, unit)
        with open(os.path.join(self.stub, "journal.jsonl"), "w") as f:
            f.write(text)
        tr = self.tracker([1, 2, 3])
        tr.tick()
        mkcg(self.cg, unit, inv=inv1)
        tr.tick()
        mkcg(self.cg, unit, inv=inv2)  # restarted, cgroup dir kept: systemctl now shows inv2
        self.show(unit, inv2, result="success", status=0)
        (r,) = tr.tick()
        self.assertEqual(
            (r["inv"], r["result"], r["exit_status"], r["result_source"]), (inv1, "exit-code", 1, "journal")
        )

    def test_flush_finalizes_pending(self):
        tr = self.tracker([1, 2, 3, 4])
        self.run_and_vanish(tr, "pft-a.service", REAL_INV)
        tr.tick()
        (r,) = tr.flush()
        self.assertEqual((r["kind"], r["result"], r["result_source"]), ("final", "unknown", "none"))


class TestJsonl(Base):
    def test_rotation_is_bounded(self):
        os.environ.update({"PFT_BUD_MAX_BYTES": "4096", "PFT_BUD_KEEP": "2"})
        conf = budget.load_conf("/nonexistent")
        for i in range(200):
            budget.append_record(conf, rec("pft-a.service", 1000 + i, MIB))
        names = sorted(os.listdir(self.data))
        self.assertEqual(names, ["samples.jsonl", "samples.jsonl.1", "samples.jsonl.2"])
        for n in names:
            self.assertLessEqual(os.path.getsize(os.path.join(self.data, n)), 4096)
        recs, bad = budget.load_records(budget.data_files(conf))
        self.assertEqual(bad, 0)
        self.assertEqual(max(r["t_last"] for r in recs), 1199)  # newest kept, oldest dropped
        self.assertGreater(min(r["t_last"] for r in recs), 1000)
        for k in ("PFT_BUD_MAX_BYTES", "PFT_BUD_KEEP"):
            os.environ.pop(k)

    def test_final_beats_running_and_torn_line(self):
        p = os.path.join(self.data, "x.jsonl")
        with open(p, "w") as f:
            f.write(json.dumps(rec("pft-a.service", 50, 5 * MIB, kind="final", inv="i")) + "\n")
            f.write(json.dumps(rec("pft-a.service", 90, 9 * MIB, kind="running", inv="i")) + "\n")
            f.write(json.dumps(rec("pft-b.service", 10, 1 * MIB, kind="running", inv="j")) + "\n")
            f.write(json.dumps(rec("pft-b.service", 20, 2 * MIB, kind="running", inv="j")) + "\n")
            f.write('{"kind": "final", "host": "validator", "unit": "pft-c.ser')
        recs, bad = budget.load_records([p])
        self.assertEqual(bad, 1)
        got = {r["unit"]: (r["kind"], r["peak_unrecl_bytes"]) for r in recs}
        self.assertEqual(got, {"pft-a.service": ("final", 5 * MIB), "pft-b.service": ("running", 2 * MIB)})

    def test_rec_view_keeps_get_semantics(self):
        r = rec("pft-a.service", 50, 5 * MIB, cap=None)
        del r["runtime_sec"]
        v = budget.Rec(r)
        self.assertEqual((v["unit"], v["peak_unrecl_bytes"], v["kind"]), ("pft-a.service", 5 * MIB, "final"))
        self.assertIsNone(v.get("mem_max", 7))  # present but null stays None, like dict.get
        self.assertEqual(v.get("runtime_sec", 7), 7)  # absent -> default
        self.assertIsNone(v.get("runtime_sec"))
        self.assertEqual(v.get("inv", "x"), "x")  # fields the report never reads are not kept
        with self.assertRaises(KeyError):
            v["runtime_sec"]
        with self.assertRaises(KeyError):
            v["inv"]

    @staticmethod
    def write_fixture(path, target_bytes, units=40):
        """Realistic final records (32-hex invocation ids, one per line) up to target_bytes."""
        n, size = 0, 0
        with open(path, "w") as f:
            while size < target_bytes:
                r = rec(f"pft-u{n % units}.service", T0 + n * 7.0, (2 + n % 50) * MIB, inv=f"{n * 2654435761:032x}")
                r["runtime_sec"] = 1.0 + (n % 13) * 0.25
                r["cpu_sec"] = 0.1 * (n % 9)
                line = json.dumps(r, sort_keys=True) + "\n"
                f.write(line)
                size += len(line)
                n += 1
        return n

    def test_report_matches_full_dict_loader(self):
        p = os.path.join(self.data, "eq.jsonl")
        n = self.write_fixture(p, 400_000)
        with open(p, "a") as f:  # a running checkpoint superseded by its final, and a lone running one
            f.write(
                json.dumps(rec("pft-u1.service", T0 + 1.0, 99 * MIB, kind="running", inv=f"{2654435761:032x}")) + "\n"
            )
            f.write(json.dumps(rec("pft-z.service", T0 + 5.0, 3 * MIB, kind="running", inv="z")) + "\n")

        def full_loader(files):  # the previous loader: whole parsed dicts
            best, bad = {}, 0
            for fn in files:
                for line in open(fn):
                    r = json.loads(line)
                    key = (r["host"], r["unit"], r["inv"])
                    old = best.get(key)
                    if (
                        old is None
                        or (r["kind"] == "final") > (old["kind"] == "final")
                        or (r["kind"] == old["kind"] and r["t_last"] >= old["t_last"])
                    ):
                        best[key] = r
            return list(best.values()), bad

        t_now = T0 + n * 7.0 + 60
        slim = budget.build_report(self.conf, t_now, [p])
        orig = budget.load_records
        try:
            budget.load_records = full_loader
            full = budget.build_report(self.conf, t_now, [p])
        finally:
            budget.load_records = orig
        self.assertEqual(slim["records"], n + 1)
        self.assertEqual(json.dumps(slim, sort_keys=True), json.dumps(full, sort_keys=True))

    def test_peak_rss_on_24mib_fixture(self):
        p = os.path.join(self.data, "big.jsonl")
        n = self.write_fixture(p, 24 * MIB)
        code = (
            "import json, resource, sys; sys.path.insert(0, sys.argv[1]); import budget; "
            "rep = budget.build_report(budget.load_conf('/nonexistent'), float(sys.argv[3]), [sys.argv[2]]); "
            "print(json.dumps({'records': rep['records'], 'units': len(rep['units']), "
            "'maxrss_kib': resource.getrusage(resource.RUSAGE_SELF).ru_maxrss}))"
        )
        out = subprocess.run(
            [sys.executable, "-c", code, BUD, p, str(T0 + n * 7.0 + 60)], capture_output=True, text=True, check=True
        )
        got = json.loads(out.stdout)
        print(f"\n24MiB fixture: {n} lines -> {got}", file=sys.stderr)
        self.assertEqual((got["records"], got["units"]), (n, 40))
        self.assertLess(got["maxrss_kib"] * 1024, 64 * MIB)  # half of the unit's own MemoryMax=128M


DAY = 86400.0
T0 = 1_795_000_000.0


class TestReport(Base):
    def rep(self, recs, t_now):
        p = os.path.join(self.data, "in.jsonl")
        with open(p, "w") as f:
            for r in recs:
                f.write(json.dumps(r) + "\n")
        return budget.build_report(self.conf, t_now, [p])

    def one(self, recs, t_now=T0 + 3 * DAY):
        units = self.rep(recs, t_now)["units"]
        self.assertEqual(len(units), 1)
        return units[0]

    def test_ok_with_flat_peaks(self):
        u = self.one([rec("pft-a.service", T0 + i * DAY, 100 * MIB) for i in range(12)], t_now=T0 + 11 * DAY)
        self.assertEqual(u["verdict"], "OK")
        self.assertEqual(u["headroom"], 5.12)
        self.assertEqual((u["proj30"], u["proj90"]), (100 * MIB, 100 * MIB))

    def test_old_histarchive_under_stopgap_warns(self):
        # the real case: ~593 MiB peak of the old verify under the 1G stop-gap = 1.73x < 2x
        recs = [rec("pft-histarchive-periodic.service", T0 + i * DAY, 593 * MIB, cap=1024 * MIB) for i in range(3)]
        u = self.one(recs)
        self.assertEqual(u["verdict"], "WARN")
        self.assertIn("headroom 1.73x < 2x", u["reasons"][0])

    def test_failed_and_unknown_runs(self):
        recs = [rec("pft-heal.service", T0 + i * DAY, 50 * MIB, result=r) for i, r in enumerate(
            ["success", "exit-code", "signal", "oom-kill", "unknown", None, "success"])]  # fmt: skip
        recs.append(rec("pft-heal.service", T0 + 7 * DAY, 50 * MIB, kind="running", result=None))
        u = self.one(recs, t_now=T0 + 7 * DAY)
        # v2 "unknown" and v1 null are neither success nor failure; a running checkpoint is not a finished run
        self.assertEqual((u["failed_runs"], u["unknown_runs"], u["oom_runs"]), (3, 2, 1))
        self.assertIn("3 failed run(s), 2 run(s) with unknown result in window", u["reasons"])
        clean = self.one([rec("pft-a.service", T0 + i * DAY, 50 * MIB) for i in range(3)])
        self.assertEqual((clean["failed_runs"], clean["unknown_runs"]), (0, 0))
        self.assertFalse(any("unknown result" in x for x in clean["reasons"]))

    def test_bounded_histarchive_fits_512(self):
        recs = [rec("pft-histarchive-periodic.service", T0 + i * DAY, 251 * MIB, cap=512 * MIB) for i in range(3)]
        u = self.one(recs)
        self.assertEqual(u["verdict"], "OK")
        self.assertEqual(u["target"], 512 * MIB)  # 2 x 251 MiB = 502 MiB, rounded up to 64 MiB steps

    def test_history_from_drops_pre_fix_runs(self):
        # the 2026-11-21 case: the collector peaked near its own 128M cap before the slim loader, ~44 MiB after it
        cap = 128 * MIB
        old = [rec("pft-budget-collect.service", T0 + i * 3600, 116 * MIB, cap=cap) for i in range(3)]
        new = [rec("pft-budget-collect.service", T0 + DAY + i * 3600, 44 * MIB, cap=cap) for i in range(3)]
        other = [rec("pft-b.service", T0 + i * 3600, 470 * MIB) for i in range(3)]  # not listed: untouched
        before = {u["unit"]: u for u in self.rep(old + new + other, T0 + 2 * DAY)["units"]}
        self.assertEqual(before["pft-budget-collect.service"]["verdict"], "FAIL")
        self.assertNotIn("history_from", before["pft-budget-collect.service"])
        os.environ["PFT_BUD_HISTORY_FROM"] = f"pft-budget-collect.service={int(T0 + DAY)}"
        try:
            self.conf = budget.load_conf("/nonexistent")
        finally:
            os.environ.pop("PFT_BUD_HISTORY_FROM")
        after = {u["unit"]: u for u in self.rep(old + new + other, T0 + 2 * DAY)["units"]}
        u = after["pft-budget-collect.service"]
        self.assertEqual((u["verdict"], u["invocations"], u["peak_unrecl_max"]), ("OK", 3, 44 * MIB))
        self.assertEqual(u["history_from"], int(T0 + DAY))
        self.assertIn("history from 2026-11-19T11:06:40Z (HISTORY_FROM)", u["reasons"])
        self.assertEqual(after["pft-b.service"], before["pft-b.service"])

    def test_peak_near_cap_fails(self):
        u = self.one([rec("pft-a.service", T0 + i * DAY, 470 * MIB) for i in range(3)])
        self.assertEqual(u["verdict"], "FAIL")
        self.assertTrue(any(">= 0.9 x cap" in r for r in u["reasons"]))

    def test_exactly_fail_fraction_fails(self):
        u = self.one([rec("pft-a.service", T0 + i * DAY, 900 * MIB, cap=1000 * MIB) for i in range(3)])
        self.assertEqual(u["verdict"], "FAIL")

    def test_just_below_fail_fraction_warns(self):
        u = self.one([rec("pft-a.service", T0 + i * DAY, 460 * MIB) for i in range(3)])  # 0.898 x 512
        self.assertEqual(u["verdict"], "WARN")

    def test_exactly_2x_headroom_is_ok(self):
        u = self.one([rec("pft-a.service", T0 + i * DAY, 256 * MIB) for i in range(3)])
        self.assertEqual(u["verdict"], "OK")

    def test_oom_fails_even_with_headroom(self):
        recs = [rec("pft-a.service", T0 + i * DAY, 10 * MIB) for i in range(2)]
        recs.append(rec("pft-a.service", T0 + 2 * DAY, 10 * MIB, oom=1, result="oom-kill"))
        u = self.one(recs)
        self.assertEqual((u["verdict"], u["oom_runs"], u["failed_runs"]), ("FAIL", 1, 1))

    def test_uncapped_recommendation(self):
        recs = [rec("pft-a.service", T0 + i * DAY, 40 * MIB, cap=None) for i in range(3)]
        u = self.one(recs)
        self.assertEqual(u["verdict"], "UNCAPPED")
        self.assertIsNone(u["proj90"])  # 3 runs < PROJ_MIN_RUNS
        self.assertEqual(u["target"], 128 * MIB)  # 2 x 40 = 80 MiB -> 128 (64 MiB steps)

    def test_uncapped_with_oom_is_fail(self):
        u = self.one([rec("pft-a.service", T0 + i * DAY, 40 * MIB, cap=None, oom=i == 2) for i in range(3)])
        self.assertEqual(u["verdict"], "FAIL")

    def test_linear_projection_hand_computed(self):
        # 12 runs, 100 + 10 i MiB on days 0..11, report on day 11: slope 10 MiB/day, 30 d -> 510, 90 d -> 1110 MiB
        recs = [rec("pft-a.service", T0 + i * DAY, (100 + 10 * i) * MIB, cap=2048 * MIB) for i in range(12)]
        u = self.one(recs, t_now=T0 + 11 * DAY)
        self.assertEqual(u["slope_per_day"], 10 * MIB)
        self.assertEqual(u["proj30"], 510 * MIB)
        self.assertEqual(u["proj90"], 1110 * MIB)
        self.assertEqual(u["verdict"], "OK")
        self.assertEqual(u["target"], 1408 * MIB)  # 1.25 x 1110 = 1387.5 MiB beats 2 x 210 MiB; 64 MiB steps

    def test_projection_30d_over_cap_fails(self):
        recs = [rec("pft-a.service", T0 + i * DAY, (100 + 10 * i) * MIB, cap=500 * MIB) for i in range(12)]
        u = self.one(recs, t_now=T0 + 11 * DAY)
        self.assertEqual(u["verdict"], "FAIL")
        self.assertTrue(any("30-day projection 510MiB >= cap 500MiB" in r for r in u["reasons"]))

    def test_projection_90d_over_cap_warns(self):
        recs = [rec("pft-a.service", T0 + i * DAY, (100 + 10 * i) * MIB, cap=1000 * MIB) for i in range(12)]
        u = self.one(recs, t_now=T0 + 11 * DAY)
        self.assertEqual(u["verdict"], "WARN")
        self.assertTrue(any("90-day projection 1110MiB >= cap 1000MiB" in r for r in u["reasons"]))

    def test_shrinking_peaks_do_not_project_down(self):
        recs = [rec("pft-a.service", T0 + i * DAY, (300 - 10 * i) * MIB) for i in range(12)]
        u = self.one(recs, t_now=T0 + 11 * DAY)
        self.assertEqual(u["slope_per_day"], 0)
        self.assertEqual(u["proj30"], 300 * MIB)

    def test_short_span_no_projection(self):
        # the live install case: runs within minutes; a fitted slope would project many GiB
        recs = [rec("pft-a.service", T0 + i * 60, (2 + 6 * i) * MIB // 10, cap=128 * MIB) for i in range(12)]
        u = self.one(recs, t_now=T0 + 720)
        self.assertEqual((u["proj30"], u["proj90"], u["verdict"]), (None, None, "OK"))
        self.assertIn("runs span 0.01 d < PROJ_MIN_SPAN_DAYS 3: no projection", u["reasons"][-1])
        recs = [rec("pft-a.service", T0 + i * DAY * 3 / 11, (100 + 10 * i) * MIB, cap=2048 * MIB) for i in range(12)]
        self.assertIsNotNone(self.one(recs, t_now=T0 + 3 * DAY)["proj30"])  # exactly 3 days: projected

    def test_too_few_runs_no_projection(self):
        # 4 days apart: only MIN_RUNS (not the span) stops the projection
        u = self.one([rec("pft-a.service", T0, 100 * MIB), rec("pft-a.service", T0 + 4 * DAY, 100 * MIB)], T0 + 4 * DAY)
        self.assertIsNone(u["proj30"])
        self.assertIn("only 2 run(s) < MIN_RUNS 3", u["reasons"][-1])

    def fixture(self, name):
        with open(os.path.join(HERE, "fixtures", name)) as f:
            return [json.loads(line) for line in f]

    def test_real_imagescan_four_runs_no_false_fail(self):
        # 2026-12-08 live regression: 4 daily pft-imagescan runs (285-510 MiB, cap 768M) projected 2382 MiB in
        # 30 d -> FAIL + PFTBudgetCapReached, and `plan` proposed a 7.4 GiB cap; too few runs to project at all
        recs = self.fixture("imagescan-validator-4runs.jsonl")
        t_now = max(r["t_last"] for r in recs) + 3600
        u = self.one(recs, t_now=t_now)
        self.assertEqual((u["invocations"], u["proj30"], u["proj90"], u["slope_per_day"]), (4, None, None, None))
        self.assertEqual(u["verdict"], "WARN")  # 768 / 510 MiB = 1.50x headroom < 2x, but no FAIL
        self.assertFalse(any("projection" in r and ">= cap" in r for r in u["reasons"]))
        self.assertIn("insufficient history: 4 run(s) < PROJ_MIN_RUNS 10: no projection", u["reasons"])
        self.assertEqual(u["target"], 1024 * MIB)  # 2 x 510 MiB, not 1.25 x a projection
        plan = budget.build_plan(self.rep(recs, t_now), self.conf)
        self.assertEqual([(p["action"], p["to"], p["proj90"]) for p in plan], [("raise", 1024 * MIB, None)])

    def test_real_imagescan_sentry_six_runs_no_false_fail(self):
        # same day on the sentry: 6 runs incl. one 36 MiB outlier, 30-day projection 860 MiB >= 768M -> FAIL
        recs = self.fixture("imagescan-sentry-6runs.jsonl")
        t_now = max(r["t_last"] for r in recs) + 3600
        u = self.one(recs, t_now=t_now)
        self.assertEqual((u["invocations"], u["proj30"], u["verdict"]), (6, None, "WARN"))
        self.assertIn("insufficient history: 6 run(s) < PROJ_MIN_RUNS 10: no projection", u["reasons"])
        self.assertEqual(u["target"], 1088 * MIB)  # 2 x 523 MiB = 1046 MiB -> 64 MiB steps

    def test_twelve_run_growing_projects(self):
        # 12 daily runs growing 20 MiB/day around a noisy line (+-3 MiB): Theil-Sen recovers ~20 MiB/day
        noise = (0, 3, -3, 2, -2, 1, -1, 3, -3, 0, 2, -2)
        recs = [rec("pft-a.service", T0 + i * DAY, (200 + 20 * i + noise[i]) * MIB, cap=768 * MIB) for i in range(12)]
        u = self.one(recs, t_now=T0 + 11 * DAY)
        self.assertTrue(19 * MIB <= u["slope_per_day"] <= 21 * MIB, u["slope_per_day"] / MIB)
        self.assertTrue(1000 * MIB <= u["proj30"] <= 1060 * MIB, u["proj30"] / MIB)  # ~420 + 30 x 20 MiB
        self.assertEqual(u["verdict"], "FAIL")  # a real trend still fails before the cap is hit
        self.assertTrue(any(r.startswith("30-day projection") for r in u["reasons"]))

    def test_flat_with_outlier_stays_flat(self):
        # 12 daily runs at 500 MiB with one 36 MiB run on day 1 (the sentry's real short scan): least squares tilts
        # to ~+14.6 MiB/day and projects ~980 MiB >= 768M (FAIL); the median of pairwise slopes stays 0
        recs = [rec("pft-a.service", T0 + i * DAY, (36 if i == 1 else 500) * MIB, cap=768 * MIB) for i in range(12)]
        u = self.one(recs, t_now=T0 + 11 * DAY)
        self.assertEqual((u["slope_per_day"], u["proj30"], u["proj90"]), (0, 500 * MIB, 500 * MIB))
        self.assertEqual(u["verdict"], "WARN")  # 768 / 500 = 1.54x headroom only
        self.assertFalse(any("projection" in r for r in u["reasons"]))

    def test_proj_min_runs_conf(self):
        os.environ["PFT_BUD_PROJ_MIN_RUNS"] = "4"
        try:
            self.conf = budget.load_conf("/nonexistent")
            recs = [rec("pft-a.service", T0 + i * DAY, 100 * MIB) for i in range(4)]
            self.assertEqual(self.one(recs, t_now=T0 + 3 * DAY)["proj30"], 100 * MIB)
            for bad in ("0", "2.5", "x"):
                os.environ["PFT_BUD_PROJ_MIN_RUNS"] = bad
                with self.assertRaises(budget.ConfError):
                    budget.load_conf("/nonexistent")
        finally:
            os.environ.pop("PFT_BUD_PROJ_MIN_RUNS")
        self.assertEqual(budget.load_conf("/nonexistent")["PROJ_MIN_RUNS"], 10)

    def test_plan_sizing_gate(self):
        u = {"peak_unrecl_max": 100 * MIB, "proj90": 4096 * MIB, "invocations": 9}
        self.assertEqual(budget.target_cap(u, self.conf), 256 * MIB)  # 2 x 100 MiB; the projection is ignored
        u["invocations"] = 10
        self.assertEqual(budget.target_cap(u, self.conf), 5120 * MIB)  # 1.25 x 4096 MiB

    def test_fit_theil_sen(self):
        self.assertEqual(budget.fit([(T0, 5), (T0, 9)]), 0.0)  # no time spread
        line = [(T0 + i * DAY, 7 * i) for i in range(1000)]  # above FIT_MAX_POINTS: thinned, still exact
        self.assertAlmostEqual(budget.fit(line), 7.0)
        spike = [(T0 + i * DAY, 1000 if i == 5 else i) for i in range(12)]
        self.assertAlmostEqual(budget.fit(spike), 1.0)

    def test_window_and_p50(self):
        recs = [rec("pft-a.service", T0 - 40 * DAY, 400 * MIB)]  # outside 30 d: ignored
        recs += [rec("pft-a.service", T0 + i, p * MIB) for i, p in enumerate((10, 30, 20, 50))]
        u = self.one(recs, t_now=T0 + 10)
        self.assertEqual(u["invocations"], 4)
        self.assertEqual(u["peak_unrecl_p50"], 25 * MIB)
        self.assertEqual(u["peak_unrecl_max"], 50 * MIB)

    def test_runtime_and_counts(self):
        recs = [rec("pft-a.service", T0 + i, MIB, runtime=r) for i, r in enumerate((3, 9, 5))]
        rep = self.rep(recs, T0 + 10)
        u = rep["units"][0]
        self.assertEqual((u["runtime_p50"], u["runtime_max"]), (5, 9))
        self.assertEqual(rep["counts"], {"OK": 1, "WARN": 0, "FAIL": 0, "UNCAPPED": 0})

    def test_hosts_are_separate(self):
        recs = [rec("pft-a.service", T0 + i, MIB, host=h) for i in range(3) for h in ("validator", "sentry")]
        rep = self.rep(recs, T0 + 10)
        self.assertEqual([(u["host"], u["invocations"]) for u in rep["units"]], [("sentry", 3), ("validator", 3)])

    def test_text_report_lines(self):
        recs = [rec("pft-a.service", T0 + i * DAY, 593 * MIB, cap=1024 * MIB) for i in range(3)]
        recs += [rec("pft-b.service", T0 + i * DAY, 40 * MIB, cap=None) for i in range(3)]
        text = budget.fmt_report(self.rep(recs, T0 + 3 * DAY))
        self.assertIn("RESULT: 0 OK, 1 WARN, 0 FAIL, 1 UNCAPPED", text)
        self.assertIn("recommend MemoryMax=128M", text)
        self.assertRegex(text, r"pft-a\.service +3 +593MiB +593MiB +594MiB +1024MiB +1\.73x")


class TestMetrics(Base):
    def test_metrics_labels_and_codes(self):
        recs = [rec("pft-a.service", T0 + i * DAY, 593 * MIB, cap=1024 * MIB) for i in range(3)]
        recs += [rec("pft-b.service", T0 + i * DAY, 40 * MIB, cap=None) for i in range(2)]
        p = os.path.join(self.data, "in.jsonl")
        with open(p, "w") as f:
            f.write("".join(json.dumps(r) + "\n" for r in recs))
        rep = budget.build_report(self.conf, T0 + 3 * DAY, [p])
        text = budget.fmt_metrics(rep, self.conf, 1234)
        lines = text.splitlines()
        self.assertIn('pft_budget_up{host="validator"} 1', lines)
        self.assertIn('pft_budget_sampler_heartbeat_timestamp_seconds{host="validator"} 1234', lines)
        self.assertIn('pft_budget_verdict{host="validator",unit="pft-a.service"} 1', lines)
        self.assertIn('pft_budget_verdict{host="validator",unit="pft-b.service"} 3', lines)
        self.assertIn(f'pft_budget_cap_bytes{{host="validator",unit="pft-a.service"}} {1024 * MIB}', lines)
        self.assertFalse(any(x.startswith('pft_budget_cap_bytes{host="validator",unit="pft-b') for x in lines))
        # zero counts are not written (absent = 0): the validator's textfile must stay under TEXT_MAX_BYTES
        self.assertFalse(any(x.startswith(("pft_budget_failed_runs{", "pft_budget_unknown_runs{")) for x in lines))
        self.assertIn("# TYPE pft_budget_unknown_runs gauge", lines)

    def test_metrics_failed_and_unknown_only_when_nonzero(self):
        recs = [rec("pft-a.service", T0 + i * DAY, 50 * MIB) for i in range(3)]
        recs += [rec("pft-b.service", T0 + i * DAY, 50 * MIB, result=r) for i, r in enumerate(["exit-code", None])]
        recs += [rec("pft-c.service", T0 + DAY, 50 * MIB, result="unknown")]
        p = os.path.join(self.data, "in.jsonl")
        with open(p, "w") as f:
            f.write("".join(json.dumps(r) + "\n" for r in recs))
        lines = budget.fmt_metrics(budget.build_report(self.conf, T0 + 3 * DAY, [p]), self.conf, 1).splitlines()
        got = sorted(x for x in lines if x.startswith(("pft_budget_failed_runs{", "pft_budget_unknown_runs{")))
        self.assertEqual(
            got,
            [
                'pft_budget_failed_runs{host="validator",unit="pft-b.service"} 1',
                'pft_budget_unknown_runs{host="validator",unit="pft-b.service"} 1',
                'pft_budget_unknown_runs{host="validator",unit="pft-c.service"} 1',
            ],
        )
        self.assertTrue(any(x.startswith('pft_budget_runs{host="validator",unit="pft-a.service"}') for x in lines))
        self.assertFalse(any(x.startswith("pft_budget_projected_30d_bytes") and "pft-b" in x for x in lines))
        for x in lines:
            if not x.startswith("#"):
                self.assertRegex(x, r'^pft_budget_[a-z0-9_]+\{host="validator"(,unit="[^"]+")?\} -?[0-9.]+$')


class TestPlanApply(Base):
    def report(self, recs, t_now=T0 + 3 * DAY):
        p = os.path.join(self.data, "in.jsonl")
        with open(p, "w") as f:
            f.write("".join(json.dumps(r) + "\n" for r in recs))
        self.datafile = p
        return budget.build_report(self.conf, t_now, [p])

    def mixed(self):
        recs = []
        for i in range(3):
            t = T0 + i * DAY
            recs += [
                rec("pft-warn.service", t, 300 * MIB, cap=512 * MIB),
                rec("pft-free.service", t, 40 * MIB, cap=None),
                rec("pft-big.service", t, 100 * MIB, cap=1024 * MIB),
                rec("postfiatd-x.service", t, 40 * MIB, cap=None),
                rec("pft-budget-sampler.service", t, 40 * MIB, cap=None),
                rec("pft-other-host.service", t, 40 * MIB, cap=None, host="sentry"),
            ]
        return recs

    def test_plan_actions_and_exclusions(self):
        plan = budget.build_plan(self.report(self.mixed()), self.conf)
        self.assertEqual(
            [(p["unit"], p["action"], p["to"]) for p in plan],
            [("pft-free.service", "set", 128 * MIB), ("pft-warn.service", "raise", 640 * MIB)],
        )
        plan = budget.build_plan(self.report(self.mixed()), self.conf, allow_lower=True)
        self.assertIn(("pft-big.service", "lower", 256 * MIB), [(p["unit"], p["action"], p["to"]) for p in plan])

    def test_never_set_on_few_runs(self):
        recs = [rec("pft-free.service", T0 + i * DAY, 40 * MIB, cap=None) for i in range(2)]
        self.assertEqual(budget.build_plan(self.report(recs), self.conf), [])

    def test_raise_even_on_one_run(self):
        recs = [rec("pft-warn.service", T0, 470 * MIB, cap=512 * MIB)]
        plan = budget.build_plan(self.report(recs), self.conf)
        self.assertEqual([(p["action"], p["to"]) for p in plan], [("raise", 960 * MIB)])

    def test_ok_unit_never_raised_by_rounding(self):
        recs = [rec("pft-ok.service", T0 + i * DAY, 50 * MIB, cap=100 * MIB) for i in range(3)]
        rep = self.report(recs)
        self.assertEqual((rep["units"][0]["verdict"], rep["units"][0]["target"]), ("OK", 128 * MIB))
        self.assertEqual(budget.build_plan(rep, self.conf), [])

    def test_never_lower_on_few_runs_or_oom(self):
        recs = [rec("pft-big.service", T0 + i * DAY, 100 * MIB, cap=1024 * MIB) for i in range(2)]
        self.assertEqual(budget.build_plan(self.report(recs), self.conf, allow_lower=True), [])
        recs = [rec("pft-big.service", T0 + i * DAY, 100 * MIB, cap=1024 * MIB, oom=i == 0) for i in range(3)]
        self.assertEqual(budget.build_plan(self.report(recs), self.conf, allow_lower=True), [])

    def run_main(self, *argv):
        import contextlib
        import io

        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = budget.main(["--conf", "/nonexistent", *argv])
        return rc, out.getvalue(), err.getvalue()

    def dropin(self, unit):
        return os.path.join(self.dropins, unit + ".d", "60-pft-budget.conf")

    def test_apply_refused_without_window_writes_nothing(self):
        self.report(self.mixed())
        rc, _, err = self.run_main("apply", "--yes", "--now", str(T0 + 3 * DAY), "--data", self.datafile)
        self.assertEqual(rc, 4)
        self.assertIn("REFUSED: no active pft-maint window", err)
        self.assertEqual(os.listdir(self.dropins), [])
        self.assertEqual(self.calls(), [])  # no daemon-reload, no systemctl at all
        self.assertEqual(self.calls("maint-calls"), ["active"])
        self.assertFalse(os.path.exists(os.path.join(self.data, "applied")))

    def test_apply_dry_run_writes_nothing(self):
        open(os.path.join(self.stub, "maint-active"), "w").close()
        self.report(self.mixed())
        rc, out, _ = self.run_main("apply", "--now", str(T0 + 3 * DAY), "--data", self.datafile)
        self.assertEqual(rc, 0)
        self.assertIn("WOULD pft-free.service MemoryMax None -> 134217728", out)
        self.assertIn("dry run", out)
        self.assertEqual((os.listdir(self.dropins), self.calls(), self.calls("maint-calls")), ([], [], []))

    def test_apply_then_rollback(self):
        open(os.path.join(self.stub, "maint-active"), "w").close()
        self.report(self.mixed())
        os.makedirs(os.path.dirname(self.dropin("pft-warn.service")))
        with open(self.dropin("pft-warn.service"), "w") as f:
            f.write("[Service]\nMemoryMax=536870912\n")
        rc, out, _ = self.run_main("apply", "--yes", "--now", str(T0 + 3 * DAY), "--data", self.datafile)
        self.assertEqual(rc, 0, out)
        self.assertIn("OK pft-free.service MemoryMax=134217728 (want 134217728)", out)
        self.assertIn("OK pft-warn.service MemoryMax=671088640 (want 671088640)", out)
        text = open(self.dropin("pft-free.service")).read()
        self.assertIn("[Service]\nMemoryMax=134217728\n", text)
        self.assertIn("measured unreclaimable peak 40MiB over 3 run(s)", text)
        self.assertEqual(oct(os.stat(self.dropin("pft-free.service")).st_mode & 0o777), "0o644")
        self.assertFalse(os.path.exists(os.path.join(self.dropins, "postfiatd-x.service.d")))
        self.assertFalse(os.path.exists(os.path.join(self.dropins, "pft-budget-sampler.service.d")))
        self.assertEqual(self.calls().count("daemon-reload"), 1)
        # rollback: the replaced file comes back, the new one goes away
        with open(os.path.join(self.stub, "memmax-pft-warn.service"), "w") as f:
            f.write("536870912\n")
        rc, out, _ = self.run_main("rollback", "--yes")
        self.assertEqual(rc, 0, out)
        self.assertFalse(os.path.exists(self.dropin("pft-free.service")))
        self.assertEqual(open(self.dropin("pft-warn.service")).read(), "[Service]\nMemoryMax=536870912\n")
        self.assertIn("OK pft-free.service MemoryMax=infinity (want infinity)", out)
        self.assertIn("OK pft-warn.service MemoryMax=536870912 (want 536870912)", out)
        self.assertEqual(self.calls().count("daemon-reload"), 2)
        rc, _, err = self.run_main("rollback", "--yes")  # the record is marked rolled back
        self.assertEqual(rc, 4)
        self.assertIn("nothing to roll back", err)

    def test_apply_detects_cap_not_in_force(self):
        open(os.path.join(self.stub, "maint-active"), "w").close()
        with open(os.path.join(self.stub, "force-memmax-pft-free.service"), "w") as f:
            f.write("infinity\n")
        self.report([rec("pft-free.service", T0 + i * DAY, 40 * MIB, cap=None) for i in range(3)])
        rc, out, _ = self.run_main("apply", "--yes", "--now", str(T0 + 3 * DAY), "--data", self.datafile)
        self.assertEqual(rc, 1)
        self.assertIn("FAIL pft-free.service MemoryMax=infinity (want 134217728)", out)

    def test_apply_reports_unapplied_cap(self):
        open(os.path.join(self.stub, "maint-active"), "w").close()
        with open(os.path.join(self.stub, "reload-rc"), "w") as f:
            f.write("1")
        self.report([rec("pft-free.service", T0 + i * DAY, 40 * MIB, cap=None) for i in range(3)])
        rc, _, _ = self.run_main("apply", "--yes", "--now", str(T0 + 3 * DAY), "--data", self.datafile)
        self.assertEqual(rc, 1)

    def test_rollback_refused_without_window(self):
        open(os.path.join(self.stub, "maint-active"), "w").close()
        self.report([rec("pft-free.service", T0 + i * DAY, 40 * MIB, cap=None) for i in range(3)])
        self.run_main("apply", "--yes", "--now", str(T0 + 3 * DAY), "--data", self.datafile)
        os.remove(os.path.join(self.stub, "maint-active"))
        n = len(self.calls())
        rc, _, err = self.run_main("rollback", "--yes")
        self.assertEqual(rc, 4)
        self.assertIn("no active pft-maint window", err)
        self.assertTrue(os.path.exists(self.dropin("pft-free.service")))
        self.assertEqual(len(self.calls()), n)

    def test_apply_refuses_excluded_unit_even_if_planned(self):
        open(os.path.join(self.stub, "maint-active"), "w").close()
        self.report([rec("pft-free.service", T0 + i * DAY, 40 * MIB, cap=None) for i in range(3)])
        orig = budget.build_plan
        budget.build_plan = lambda *a, **k: [{"unit": "docker.service", "action": "set", "from": None, "to": MIB,
                                              "peak": 1, "proj90": None, "runs": 3}]  # fmt: skip
        try:
            rc, _, err = self.run_main("apply", "--yes", "--now", str(T0 + 3 * DAY), "--data", self.datafile)
        finally:
            budget.build_plan = orig
        self.assertEqual(rc, 4)
        self.assertIn("docker.service is excluded", err)
        self.assertEqual((os.listdir(self.dropins), self.calls()), ([], []))


class TestConf(Base):
    def conf_file(self, text):
        p = os.path.join(self.tmp, "c.env")
        with open(p, "w") as f:
            f.write(text)
        return p

    def test_shell_keys_ignored_unknown_rejected(self):
        os.environ.pop("PFT_BUD_HOST")
        c = budget.load_conf(self.conf_file("# c\nHOST=sentry\nPULL_SSH=ssh x\nTEXT_MAX_BYTES=1\nINTERVAL=0.5\n"))
        self.assertEqual((c["HOST"], c["INTERVAL"]), ("sentry", 0.5))
        with self.assertRaises(budget.ConfError):
            budget.load_conf(self.conf_file("NOPE=1\n"))

    def test_history_from_parsed_and_checked(self):
        c = budget.load_conf(self.conf_file("HISTORY_FROM=pft-a.service=1795000000 pft-b@x.service=1795000001\n"))
        self.assertEqual(c["HISTORY_FROM"], {"pft-a.service": 1795000000, "pft-b@x.service": 1795000001})
        self.assertEqual(budget.load_conf("/nonexistent")["HISTORY_FROM"], {})
        for bad in (
            "pft-a.service",
            "pft-a=1795000000",
            "pft-a.service=17950",
            "pft-a.service=now",
            "a b.service=1795000000",
        ):
            with self.assertRaises(budget.ConfError, msg=bad):
                budget.load_conf(self.conf_file(f"HISTORY_FROM={bad}\n"))

    def test_bad_values(self):
        for k, v in (("HOST", "Pft Agent"), ("INTERVAL", "0"), ("KEEP", "1.5"), ("FAIL_FRACTION", "2"),
                     ("MAX_BYTES", "100"), ("WINDOW_DAYS", "x"), ("JOURNAL_WAIT_SEC", "0"),
                     ("JOURNAL_TIMEOUT", "2.5"), ("JOURNAL_MAX_LINES", "-1")):  # fmt: skip
            os.environ["PFT_BUD_" + k] = v
            with self.assertRaises(budget.ConfError, msg=k):
                budget.load_conf("/nonexistent")
            os.environ.pop("PFT_BUD_" + k)
        os.environ["PFT_BUD_HOST"] = "validator"

    def test_cli_rc(self):
        p = os.path.join(self.data, "in.jsonl")
        for peak, want in ((100, 0), (300, 2), (480, 1)):
            with open(p, "w") as f:
                f.write("".join(json.dumps(rec("pft-a.service", T0 + i, peak * MIB)) + "\n" for i in range(3)))
            r = subprocess.run([sys.executable, HELPER, "--conf", "/nonexistent", "report", "--now", str(T0 + 9),
                                "--data", p], capture_output=True, text=True, env=dict(os.environ))  # fmt: skip
            self.assertEqual(r.returncode, want, r.stdout + r.stderr)
        r = subprocess.run([sys.executable, HELPER, "--conf", self.conf_file("BAD\n"), "report"], capture_output=True,
                           text=True)  # fmt: skip
        self.assertEqual(r.returncode, 3)


class TestShell(Base):
    def sh(self, *args, extra=None):
        env = dict(os.environ, PFT_BUD_HELPER=HELPER, PFT_BUD_CONF="/nonexistent", PFT_BUD_TEXTFILE_DIR=self.textdir)
        env.update(extra or {})
        return subprocess.run(["bash", SH, *args], capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)

    def seed(self, n=3, peak=100):
        with open(os.path.join(self.data, "samples.jsonl"), "w") as f:
            f.write("".join(json.dumps(rec("pft-a.service", T0 + i, peak * MIB)) + "\n" for i in range(n)))
        with open(os.path.join(self.data, "heartbeat"), "w") as f:
            f.write(f"{int(T0) + 5}\n")

    def test_collect_writes_validated_textfile(self):
        self.seed()
        r = self.sh("collect", extra={"PFT_BUD_NOW": str(T0 + 10)})
        self.assertEqual(r.returncode, 0, r.stderr)
        f = os.path.join(self.textdir, "pft_budget_validator.prom")
        text = open(f).read()
        self.assertIn('pft_budget_up{host="validator"} 1\n', text)
        self.assertIn('pft_budget_sampler_heartbeat_timestamp_seconds{host="validator"} 1795000005\n', text)
        self.assertIn('pft_budget_verdict{host="validator",unit="pft-a.service"} 0\n', text)
        self.assertTrue(text.endswith("\n") and not text.endswith("\n\n"))
        self.assertEqual(self.sh("validate", f, "validator").returncode, 0)
        r = self.sh("validate", f, "sentry")
        self.assertEqual(r.returncode, 2)
        self.assertIn('first label is not host="sentry"', r.stdout)

    def test_collect_over_budget_is_up0(self):
        self.seed()
        r = self.sh("collect", extra={"PFT_BUD_NOW": str(T0 + 10), "PFT_BUD_TEXT_MAX_BYTES": "4096"})
        self.assertEqual(r.returncode, 0)  # the small report fits
        with open(os.path.join(self.data, "samples.jsonl"), "a") as f:
            for i in range(80):
                f.write(json.dumps(rec(f"pft-u{i}.service", T0 + 1, MIB)) + "\n")
        r = self.sh("collect", extra={"PFT_BUD_NOW": str(T0 + 10), "PFT_BUD_TEXT_MAX_BYTES": "4096"})
        self.assertEqual(r.returncode, 1)
        self.assertIn("over TEXT_MAX_BYTES 4096: up 0", r.stderr)
        text = open(os.path.join(self.textdir, "pft_budget_validator.prom")).read()
        self.assertIn('pft_budget_up{host="validator"} 0\n', text)
        self.assertNotIn("pft_budget_verdict", text)

    def test_collect_helper_failure_is_up0(self):
        self.seed()
        r = self.sh("collect", extra={"PFT_BUD_INTERVAL": "0"})
        self.assertEqual(r.returncode, 1)
        text = open(os.path.join(self.textdir, "pft_budget_validator.prom")).read()
        self.assertEqual(text.splitlines()[-1], 'pft_budget_up{host="validator"} 0')

    def test_validate_rejects_foreign_and_malformed(self):
        p = os.path.join(self.tmp, "t.prom")
        for body, why in (
            ('node_x{host="validator"} 1\npft_budget_up{host="validator"} 1\n', "not a pft_budget_ sample"),
            ('pft_budget_up{host="validator"} one\n', "malformed sample"),
            ('pft_budget_verdict{host="validator",unit="a"} 1\n', "no pft_budget_up sample"),
            ("pft_budget_up 1\n", "not a pft_budget_ sample"),
        ):
            with open(p, "w") as f:
                f.write(body)
            r = self.sh("validate", p, "validator")
            self.assertEqual(r.returncode, 2, body)
            self.assertIn(why, r.stdout)

    def test_status(self):
        self.seed()
        r = self.sh("status", extra={"PFT_BUD_NOW": str(T0 + 65)})
        self.assertEqual(r.returncode, 0)
        self.assertIn("last scan 60s ago", r.stdout)
        r = self.sh("status", extra={"PFT_BUD_NOW": str(T0 + 306)})
        self.assertEqual(r.returncode, 4)
        self.assertIn("STALE, last scan 301s ago (> 300s)", r.stdout)
        os.remove(os.path.join(self.data, "heartbeat"))
        self.assertEqual(self.sh("status").returncode, 4)

    def test_report_passthrough_rc(self):
        self.seed(peak=480)
        r = self.sh("report", "--now", str(T0 + 10))
        self.assertEqual(r.returncode, 1)
        self.assertIn("RESULT: 0 OK, 0 WARN, 1 FAIL, 0 UNCAPPED", r.stdout)

    def test_pull(self):
        ssh = os.path.join(self.stub, "fake-ssh")
        with open(ssh, "w") as f:  # "$PULL_SSH cat -- REMOTE/FILE" -> cat of the local copy
            f.write('#!/bin/sh\n[ "$1" = cat ] && [ "$2" = -- ] || exit 9\nexec cat "$3"\n')
        os.chmod(ssh, 0o755)
        remote = os.path.join(self.tmp, "remote")
        os.makedirs(remote)
        good = 'pft_budget_up{host="sentry"} 1\npft_budget_verdict{host="sentry",unit="pft-a.service"} 0\n'
        with open(os.path.join(remote, "pft_budget_sentry.prom"), "w") as f:
            f.write(good)
        env = {"PFT_BUD_PULL_SSH": ssh, "PFT_BUD_REMOTE_DIR": remote}
        r = self.sh("pull", "--host", "sentry", extra=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(open(os.path.join(self.textdir, "pft_budget_sentry.prom")).read(), good)
        with open(os.path.join(remote, "pft_budget_sentry.prom"), "w") as f:
            f.write('pft_budget_up{host="validator"} 1\n')  # a file for the wrong host is refused, old one kept
        r = self.sh("pull", "--host", "sentry", extra=env)
        self.assertEqual(r.returncode, 2)
        self.assertIn('validation failed: line 1: first label is not host="sentry"', r.stderr)
        self.assertEqual(open(os.path.join(self.textdir, "pft_budget_sentry.prom")).read(), good)
        self.assertEqual([n for n in os.listdir(self.textdir) if n.startswith(".")], [])
        r = self.sh("pull", extra=env)
        self.assertEqual(r.returncode, 3)
        self.assertIn("pull needs --host NAME", r.stderr)
        self.assertEqual(self.sh("pull", "--host", "Bad Host", extra=env).returncode, 3)

    def test_usage(self):
        self.assertEqual(self.sh("bogus").returncode, 3)
        self.assertEqual(self.sh("pull").returncode, 3)  # no --host
        self.assertEqual(self.sh("pull", "--host", "sentry").returncode, 3)  # no PULL_SSH (conf only)
        self.assertEqual(self.sh("version").stdout, "pft-budget 1\n")


class TestUnits(unittest.TestCase):
    def unit(self, name):
        return open(os.path.join(BUD, "systemd", name)).read()

    def test_sampler_unit_caps_itself(self):
        u = self.unit("pft-budget-sampler.service")
        self.assertIn("\nMemoryMax=64M\n", u)
        self.assertIn("\nCPUQuota=", u)
        self.assertIn("\nProtectSystem=strict\n", u)
        self.assertIn("\nReadWritePaths=/var/lib/pft-budget\n", u)
        self.assertIn("budget.py --conf /etc/pft-budget.env sample\n", u)

    def test_sampler_reads_journal_unprivileged(self):
        u = self.unit("pft-budget-sampler.service")
        self.assertIn("\nUser=pft-budget\n", u)
        self.assertIn("\nSupplementaryGroups=systemd-journal\n", u)
        self.assertIn("\nCapabilityBoundingSet=\n", u)

    def test_collect_unit(self):
        u = self.unit("pft-budget-collect.service")
        self.assertIn("ExecStart=/usr/local/bin/pft-budget collect", u)
        self.assertIn("\nMemoryMax=", u)


if __name__ == "__main__":
    unittest.main()
