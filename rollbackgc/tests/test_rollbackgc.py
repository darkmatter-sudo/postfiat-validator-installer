#!/usr/bin/env python3
"""Tests for pft-rollbackgc (pft_rollbackgc.py + pft-rollbackgc.sh) against a fake docker CLI and fixture state.

fixtures/sentry-state.json has the shape of a real sentry (ids/volume ids replaced): the live postfiatd-sentry, four
stopped rollback copies sharing its three volumes, and one unrelated container. fixtures/refs/ holds the add-on
state files that name three of them as old_container (plus a superseded, timestamped seccomp state that must not
count). NOW = 2026-12-08T15:00:00Z.
Run: TMPDIR=$HOME/.cache python3 -m pytest -q -p no:cacheprovider rollbackgc/tests
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
sys.path.insert(0, PKG)
import pft_rollbackgc as rbgc

HELPER = os.path.join(PKG, "pft_rollbackgc.py")
SH = os.path.join(PKG, "pft-rollbackgc.sh")
FAKE = os.path.join(HERE, "fake_docker.py")
FIX = os.path.join(HERE, "fixtures")
NOW = 1796742000
DAY = 86400
LIVE = "postfiatd-sentry"
C_SC_NEW = "postfiatd-sentry-presc-20261202T235448Z"
C_SC_OLD = "postfiatd-sentry-presc-20261202T061355Z"
C_AA = "postfiatd-sentry-preaa-20261103T121134Z"
C_CONF = "postfiatd-sentry-preconfine-20261024T222524Z"


def iso(epoch):
    return subprocess.run(
        ["date", "-u", "-d", f"@{int(epoch)}", "+%Y-%m-%dT%H:%M:%S.000000000Z"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()


class Env(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp(prefix="rbgc-")
        self.stub = os.path.join(self.d, "stub")
        os.mkdir(self.stub)
        shutil.copy(os.path.join(FIX, "sentry-state.json"), os.path.join(self.stub, "state.json"))
        self.refs = os.path.join(self.d, "refs")
        shutil.copytree(os.path.join(FIX, "refs"), self.refs)
        self.tf = os.path.join(self.d, "textfile")
        os.mkdir(self.tf)
        self.conf = os.path.join(self.d, "rbgc.env")
        self.write_conf()
        self.env = dict(
            os.environ,
            STUB=self.stub,
            PFT_RBGC_TEST="1",
            PFT_RBGC_DOCKER=f"{sys.executable} -I {FAKE}",
            PFT_RBGC_HELPER=HELPER,
            PFT_RBGC_CONF=self.conf,
            PFT_RBGC_TEXTFILE_DIR=self.tf,
        )

    def tearDown(self):
        # no test may ever produce a call outside the fake docker's allow-list
        calls = self.calls()
        self.assertNotIn("FORBIDDEN", calls)
        for line in calls.splitlines():
            if line.startswith("rm "):
                self.assertRegex(line, r"^rm [a-z0-9-]+-pre[a-z]+-[0-9A-Za-z_.-]+$")
        shutil.rmtree(self.d)

    def write_conf(self, **kw):
        c = {
            "HOST": "sentry",
            "CONTAINERS": LIVE,
            "RETENTION_DAYS": "3",
            "KEEP_MAX": "1",
            "REF_GLOBS": " ".join(
                os.path.join(self.refs, p) for p in ("apparmor/apply-*.json", "seccomp/apply-*.json", "confine/*.json")
            ),
        }
        c.update(kw)
        with open(self.conf, "w", encoding="utf-8") as fh:
            fh.write("".join(f"{k}={v}\n" for k, v in c.items()))

    def state(self):
        with open(os.path.join(self.stub, "state.json"), encoding="utf-8") as fh:
            return json.load(fh)

    def edit(self, name, fn):
        st = self.state()
        for c in st["containers"]:
            if c["Name"] == "/" + name:
                fn(c)
        with open(os.path.join(self.stub, "state.json"), "w", encoding="utf-8") as fh:
            json.dump(st, fh)

    def add_copy(self, name, finished, **over):
        st = self.state()
        base = json.loads(json.dumps(next(c for c in st["containers"] if c["Name"] == "/" + C_SC_OLD)))
        base.update(Id=f"{abs(hash(name)):064x}"[:64], Name="/" + name)
        base["State"]["FinishedAt"] = iso(finished)
        for k, v in over.items():
            base[k] = v
        st["containers"].append(base)
        with open(os.path.join(self.stub, "state.json"), "w", encoding="utf-8") as fh:
            json.dump(st, fh)

    def calls(self):
        p = os.path.join(self.stub, "calls")
        return open(p, encoding="utf-8").read() if os.path.exists(p) else ""

    def run_helper(self, *args):
        r = subprocess.run(
            [sys.executable, "-I", HELPER, "--conf", self.conf, "--now", str(NOW), *args],
            capture_output=True,
            text=True,
            env=self.env,
            check=False,
        )
        return r.returncode, r.stdout + r.stderr

    def run_sh(self, *args):
        r = subprocess.run(["bash", SH, *args], capture_output=True, text=True, env=self.env, check=False)
        return r.returncode, r.stdout + r.stderr

    def copies(self, out):
        return {m.group(1): m.group(2) for m in re.finditer(r"^COPY (\S+) (\S+) ", out, re.MULTILINE)}


class TestInventory(Env):
    def test_list_classifies_the_sentry_shape(self):
        rc, out = self.run_helper("list")
        self.assertEqual(rc, 0, out)
        self.assertEqual(
            self.copies(out),
            {C_SC_NEW: "KEEP-referenced", C_SC_OLD: "RETIRE", C_AA: "KEEP-referenced", C_CONF: "KEEP-referenced"},
        )
        self.assertIn(f"COPY {C_SC_OLD} RETIRE status=exited restart=no age=6.4d", out)
        self.assertIn("shared_volumes=3", out)
        self.assertNotIn("pft-prometheus", out)
        self.assertIn("SUMMARY copies=4 eligible=1 unsafe=0 referenced=3 dangling=0 live_missing=0", out)

    def test_superseded_timestamped_state_is_not_a_reference(self):
        _rc, out = self.run_helper("list", "--json")
        rep = json.loads(out)
        old = next(c for c in rep["copies"] if c["name"] == C_SC_OLD)
        self.assertEqual(old["referenced_by"], [])
        self.assertEqual(old["findings"], ["shared_volume", "eligible_stale"])
        self.assertEqual(old["shared_volumes"], sorted(old["shared_volumes"]))
        self.assertEqual(len(old["shared_volumes"]), 3)

    def test_check_exit_2_with_an_eligible_copy(self):
        rc, out = self.run_helper("check")
        self.assertEqual(rc, 2, out)
        self.assertIn("RESULT ELIGIBLE -> exit 2", out)

    def test_retention_boundary(self):
        self.write_conf(RETENTION_DAYS="7")  # 6.4 d old: inside retention, and the only unreferenced copy (rank 0)
        rc, out = self.run_helper("check")
        self.assertEqual(rc, 0, out)
        self.assertEqual(self.copies(out)[C_SC_OLD], "KEEP-recent")

    def test_keep_max_marks_older_young_copies(self):
        self.add_copy("postfiatd-sentry-prenet-20261208T100000Z", NOW - DAY)
        self.add_copy("postfiatd-sentry-prenet-20261208T120000Z", NOW - DAY / 2)
        self.write_conf(RETENTION_DAYS="7", KEEP_MAX="1")
        _rc, out = self.run_helper("list", "--json")
        rep = {c["name"]: c for c in json.loads(out)["copies"]}
        self.assertEqual(rep["postfiatd-sentry-prenet-20261208T120000Z"]["decision"], "KEEP-recent")
        self.assertIn("eligible_over_keep_max", rep["postfiatd-sentry-prenet-20261208T100000Z"]["findings"])
        self.assertIn("eligible_over_keep_max", rep[C_SC_OLD]["findings"])
        self.write_conf(RETENTION_DAYS="7", KEEP_MAX="3")
        rc, out = self.run_helper("check")
        self.assertEqual(rc, 0, out)

    def test_running_copy_is_unsafe_exit_1(self):
        self.edit(C_SC_OLD, lambda c: c["State"].update(Running=True, Status="running"))
        rc, out = self.run_helper("check")
        self.assertEqual(rc, 1, out)
        self.assertIn(f"COPY {C_SC_OLD} UNSAFE status=running", out)
        self.assertIn("unsafe_running", out)

    def test_restart_policy_copy_is_unsafe_exit_1(self):
        self.edit(C_AA, lambda c: c["HostConfig"]["RestartPolicy"].update(Name="always"))
        rc, out = self.run_helper("check")
        self.assertEqual(rc, 1, out)
        self.assertRegex(out, rf"COPY {C_AA} UNSAFE .*restart=always.*unsafe_restart_policy")

    def test_image_differs_finding(self):
        self.edit(C_CONF, lambda c: c.update(Image="sha256:" + "ab" * 32))
        _rc, out = self.run_helper("list")
        self.assertRegex(out, rf"COPY {C_CONF} KEEP-referenced .*findings=referenced,shared_volume,image_differs")

    def test_rolled_back_state_does_not_reference(self):
        p = os.path.join(self.refs, "apparmor/apply-postfiatd-sentry.json")
        st = json.load(open(p, encoding="utf-8"))
        st["rolled_back"] = True
        json.dump(st, open(p, "w", encoding="utf-8"))
        _rc, out = self.run_helper("list")
        self.assertEqual(self.copies(out)[C_AA], "RETIRE")

    def test_dangling_reference_reported(self):
        self.edit(C_CONF, lambda c: c.update(Name="/renamed-by-hand"))
        _rc, out = self.run_helper("list")
        self.assertIn(f"DANGLING {C_CONF} referenced by", out)
        self.assertIn("dangling=1", out)

    def test_live_missing_exit_1(self):
        self.write_conf(CONTAINERS="postfiatd")
        rc, out = self.run_helper("check")
        self.assertEqual(rc, 1, out)
        self.assertIn("LIVE postfiatd MISSING", out)

    def test_conf_refusals(self):
        for kw, why in (
            ({"KEEP_MAX": "-1"}, "bad KEEP_MAX"),
            ({"CONTAINERS": "a;b"}, "bad CONTAINERS"),
            ({"BOGUS": "1"}, "unknown key BOGUS"),
        ):
            self.write_conf(**kw)
            rc, out = self.run_helper("check")
            self.assertEqual(rc, 3, out)
            self.assertIn(why, out)

    def test_docker_unreadable_exit_4(self):
        self.env["PFT_RBGC_DOCKER"] = "false"
        rc, out = self.run_helper("check")
        self.assertEqual(rc, 4, out)
        self.assertIn("docker ps failed", out)

    def test_parse_ts(self):
        self.assertIsNone(rbgc.parse_ts("0001-01-01T00:00:00Z"))
        self.assertEqual(rbgc.parse_ts("2026-12-08T15:00:00.123456789Z"), NOW)
        self.assertEqual(rbgc.parse_ts("2026-12-08T20:30:00+05:30"), NOW)


class TestRetire(Env):
    def rms(self):
        return [line for line in self.calls().splitlines() if line.startswith("rm")]

    def test_dry_run_is_default_and_changes_nothing(self):
        before = self.state()
        rc, out = self.run_helper("retire")
        self.assertEqual(rc, 2, out)
        self.assertIn(f"PLAN docker rm {C_SC_OLD}   (eligible_stale, age 6.4d, shares 3 volume(s)", out)
        for c in (C_SC_NEW, C_AA, C_CONF):
            self.assertIn(f"REFUSE {c}: referenced by ", out)
        self.assertIn("RESULT dry run: 1 copy/copies would be removed (add --apply)", out)
        self.assertEqual(self.rms(), [])
        self.assertEqual(self.state(), before)

    def test_apply_removes_only_the_eligible_copy_by_exact_name(self):
        rc, out = self.run_helper("retire", "--apply")
        self.assertEqual(rc, 0, out)
        self.assertEqual(self.rms(), [f"rm {C_SC_OLD}"])
        names = {c["Name"].lstrip("/") for c in self.state()["containers"]}
        self.assertNotIn(C_SC_OLD, names)
        self.assertTrue({LIVE, C_SC_NEW, C_AA, C_CONF} <= names)
        self.assertEqual(len(self.state()["volumes"]), 3)
        self.assertIn("ASSERT ok volumes (3) identical; live id, mounts, running and server_state unchanged", out)
        self.assertIn("RESULT removed 1/1; assertions PASS", out)
        rc, out = self.run_helper("check")
        self.assertEqual(rc, 0, out)
        self.assertIn("RESULT OK -> exit 0", out)
        rc, out = self.run_helper("retire", "--apply")
        self.assertEqual(rc, 0, out)
        self.assertIn("RESULT nothing eligible: no change", out)
        self.assertEqual(len(self.rms()), 1)

    # negative controls: each must refuse with its exact reason and remove nothing
    def test_control_running_copy_refused(self):
        self.edit(C_SC_OLD, lambda c: c["State"].update(Running=True, Status="running"))
        rc, out = self.run_helper("retire", "--apply")
        self.assertIn(f"REFUSE {C_SC_OLD}: running", out)
        self.assertEqual((rc, self.rms()), (0, []))

    def test_control_restart_policy_refused(self):
        self.edit(C_SC_OLD, lambda c: c["HostConfig"]["RestartPolicy"].update(Name="unless-stopped"))
        rc, out = self.run_helper("retire", "--apply")
        self.assertIn(f"REFUSE {C_SC_OLD}: restart policy unless-stopped", out)
        self.assertEqual((rc, self.rms()), (0, []))

    def test_control_referenced_refused(self):
        p = os.path.join(self.refs, "confine/extra.json")
        json.dump({"old_container": C_SC_OLD}, open(p, "w", encoding="utf-8"))
        rc, out = self.run_helper("retire", "--apply")
        self.assertIn(f"REFUSE {C_SC_OLD}: referenced by {p}", out)
        self.assertEqual((rc, self.rms()), (0, []))

    def test_control_young_copy_refused(self):
        self.write_conf(RETENTION_DAYS="30")
        rc, out = self.run_helper("retire", "--apply")
        self.assertIn(f"REFUSE {C_SC_OLD}: within RETENTION_DAYS and KEEP_MAX (age 6.4d)", out)
        self.assertEqual((rc, self.rms()), (0, []))

    def test_control_live_not_full_refused(self):
        with open(os.path.join(self.stub, "server_state"), "w", encoding="utf-8") as fh:
            fh.write("syncing")
        rc, out = self.run_helper("retire", "--apply")
        self.assertIn("REFUSED: live server_state is syncing, not full/proposing", out)
        self.assertEqual((rc, self.rms()), (4, []))

    def test_control_changed_since_plan_refused(self):
        with open(os.path.join(self.stub, "flip-restart"), "w", encoding="utf-8") as fh:
            fh.write(C_SC_OLD)  # `inspect NAME` (the re-read right before rm) reports restart policy always
        rc, out = self.run_helper("retire", "--apply")
        self.assertIn(f"REFUSED {C_SC_OLD}: changed since the plan (id/state/restart policy/reference)", out)
        self.assertEqual((rc, self.rms()), (4, []))

    def test_control_volume_loss_fails_the_assertion(self):
        st = self.state()
        anon = next(v for v in st["volumes"] if len(v) == 64)
        with open(os.path.join(self.stub, "rm-drops-volume"), "w", encoding="utf-8") as fh:
            fh.write(anon)  # what `docker rm -v` would risk: the shared anonymous log volume disappears
        rc, out = self.run_helper("retire", "--apply")
        self.assertEqual(rc, 1, out)
        self.assertIn("ASSERT FAIL volume list changed", out)
        self.assertIn("assertions FAIL", out)

    def test_control_rm_failure_exit_1(self):
        with open(os.path.join(self.stub, "rm-rc"), "w", encoding="utf-8") as fh:
            fh.write("1")
        rc, out = self.run_helper("retire", "--apply")
        self.assertEqual(rc, 1, out)
        self.assertIn(f"RM {C_SC_OLD} exit=1", out)


class TestWrapper(Env):
    def test_collect_writes_a_valid_textfile(self):
        rc, out = self.run_sh("collect")
        self.assertEqual(rc, 0, out)
        f = os.path.join(self.tf, "pft_rollbackgc_sentry.prom")
        text = open(f, encoding="utf-8").read()
        for line in (
            'pft_rollbackgc_up{host="sentry"} 1',
            'pft_rollbackgc_copies{host="sentry",container="postfiatd-sentry"} 4',
            'pft_rollbackgc_eligible_copies{host="sentry",container="postfiatd-sentry"} 1',
            'pft_rollbackgc_unsafe_copies{host="sentry",container="postfiatd-sentry"} 0',
            'pft_rollbackgc_referenced_copies{host="sentry",container="postfiatd-sentry"} 3',
            'pft_rollbackgc_findings{host="sentry",kind="shared_volume"} 4',
        ):
            self.assertIn(line + "\n", text)
        self.assertEqual(oct(os.stat(f).st_mode & 0o777), "0o644")
        rc, out = self.run_sh("validate", f, "sentry")
        self.assertEqual(rc, 0, out)
        rc, out = self.run_sh("validate", f, "validator")
        self.assertEqual(rc, 2, out)
        self.assertIn('first label is not host="validator"', out)

    def test_collect_writes_up_0_when_docker_fails(self):
        self.env["PFT_RBGC_DOCKER"] = "false"
        rc, out = self.run_sh("collect")
        self.assertEqual(rc, 1, out)
        text = open(os.path.join(self.tf, "pft_rollbackgc_sentry.prom"), encoding="utf-8").read()
        self.assertIn('pft_rollbackgc_up{host="sentry"} 0\n', text)

    def test_validate_rejects_foreign_lines(self):
        f = os.path.join(self.d, "bad.prom")
        for body, why in (
            ('pft_other{host="sentry"} 1\n', "not a pft_rollbackgc_ sample"),
            ('pft_rollbackgc_copies{host="sentry"} x\n', "malformed sample"),
            ('pft_rollbackgc_copies{host="sentry"} 1\n', "no pft_rollbackgc_up sample"),
        ):
            open(f, "w", encoding="utf-8").write(body)
            rc, out = self.run_sh("validate", f, "sentry")
            self.assertEqual(rc, 2, out)
            self.assertIn(why, out)

    def test_pull_copies_and_validates(self):
        remote = os.path.join(self.d, "remote")
        os.mkdir(remote)
        self.env["PFT_RBGC_TEXTFILE_DIR"] = remote
        self.assertEqual(self.run_sh("collect")[0], 0)
        self.env.update(PFT_RBGC_TEXTFILE_DIR=self.tf, PFT_RBGC_REMOTE_DIR=remote, PFT_RBGC_PULL_SSH="env")
        rc, out = self.run_sh("pull", "--host", "sentry")
        self.assertEqual(rc, 0, out)
        self.assertTrue(os.path.exists(os.path.join(self.tf, "pft_rollbackgc_sentry.prom")))
        rc, out = self.run_sh("pull", "--host", "validator")
        self.assertEqual(rc, 1, out)
        self.assertEqual(sorted(os.listdir(self.tf)), ["pft_rollbackgc_sentry.prom"])


class TestVanishedRace(Env):
    """Containers that disappear between `docker ps` and `docker inspect` (docker run --rm, re-creates)."""

    GHOST = "a" * 64

    def hook(self, name, text):
        with open(os.path.join(self.stub, name), "w", encoding="utf-8") as fh:
            fh.write(text)

    def ids(self):
        return [c["Id"] for c in self.state()["containers"]]

    def metric(self, text, name):
        m = re.search(rf"^pft_rollbackgc_{name}\{{[^}}]*\}} (\S+)$", text, re.MULTILINE)
        return m and m.group(1)

    def test_surviving_containers_are_reported_when_one_vanished(self):
        self.hook("vanish", self.GHOST)
        rc, out = self.run_helper("list")
        self.assertEqual(rc, 0, out)
        self.assertEqual(
            self.copies(out),
            {C_SC_NEW: "KEEP-referenced", C_SC_OLD: "RETIRE", C_AA: "KEEP-referenced", C_CONF: "KEEP-referenced"},
        )
        self.assertIn("SUMMARY copies=4 eligible=1 unsafe=0 referenced=3 dangling=0 live_missing=0", out)
        self.assertIn("VANISHED 1 container(s) removed between docker ps and docker inspect: aaaaaaaaaaaa", out)
        self.assertIn(f"inspect {' '.join(self.ids())} {self.GHOST}\n", self.calls())

    def test_collect_stays_up_with_vanished_gauge(self):
        self.hook("vanish", self.GHOST)
        rc, out = self.run_sh("collect")
        self.assertEqual(rc, 0, out)
        text = open(os.path.join(self.tf, "pft_rollbackgc_sentry.prom"), encoding="utf-8").read()
        self.assertIn('pft_rollbackgc_up{host="sentry"} 1\n', text)
        self.assertIn('pft_rollbackgc_vanished_containers{host="sentry"} 1\n', text)
        self.assertIn('pft_rollbackgc_copies{host="sentry",container="postfiatd-sentry"} 4\n', text)
        self.assertEqual(self.run_sh("validate", os.path.join(self.tf, "pft_rollbackgc_sentry.prom"), "sentry")[0], 0)

    def test_vanished_gauge_is_0_without_a_race(self):
        rc, out = self.run_helper("metrics")
        self.assertEqual(rc, 0, out)
        self.assertEqual(self.metric(out, "vanished_containers"), "0")
        self.assertNotIn("VANISHED", self.run_helper("list")[1])

    def test_all_listed_containers_vanished(self):
        ids = self.ids()
        self.hook("vanish", "\n".join(ids))
        rc, out = self.run_helper("metrics")
        self.assertEqual(rc, 0, out)
        self.assertEqual(self.metric(out, "up"), "1")
        self.assertEqual(self.metric(out, "vanished_containers"), str(len(ids)))
        self.assertEqual(self.metric(out, "live_present"), "0")
        self.assertEqual(self.metric(out, "copies"), "0")

    def test_case_variants_of_no_such_object(self):
        for style in ("29", "2x", "upper"):
            with self.subTest(style=style):
                self.hook("vanish", self.GHOST)
                self.hook("err-style", style)
                rc, out = self.run_helper("metrics")
                self.assertEqual(rc, 0, out)
                self.assertEqual(self.metric(out, "vanished_containers"), "1")

    def assert_fails_closed(self, why):
        rc, out = self.run_helper("metrics")
        self.assertEqual(rc, 4, out)
        self.assertIn(why, out)
        self.assertNotIn("pft_rollbackgc_up", out)
        rc, out = self.run_sh("collect")
        self.assertEqual(rc, 1, out)
        text = open(os.path.join(self.tf, "pft_rollbackgc_sentry.prom"), encoding="utf-8").read()
        self.assertIn('pft_rollbackgc_up{host="sentry"} 0\n', text)
        self.assertNotIn("vanished_containers", text)

    def test_mixed_vanished_and_permission_error_fails_closed(self):
        self.hook("vanish", self.GHOST)
        self.hook("inspect-stderr", "permission denied while trying to connect to the docker API at unix:///x.sock")
        self.assert_fails_closed("docker inspect failed: error: no such object")

    def test_daemon_error_fails_closed(self):
        self.hook(
            "inspect-stderr", "Cannot connect to the Docker daemon at unix:///x.sock. Is the docker daemon running?"
        )
        self.hook("inspect-stdout", "[]")
        self.assert_fails_closed("docker inspect failed: Cannot connect to the Docker daemon")

    def test_no_such_object_for_an_unlisted_id_fails_closed(self):
        self.hook("vanish", self.GHOST)
        self.hook("inspect-stderr", "error: no such object: " + "b" * 64)
        self.assert_fails_closed("docker inspect failed")

    def test_malformed_partial_json_fails_closed(self):
        self.hook("vanish", self.GHOST)
        self.hook("inspect-stdout", '[{"Id": ')
        self.assert_fails_closed("pft-rollbackgc: Expecting value")

    def test_non_array_partial_json_fails_closed(self):
        self.hook("vanish", self.GHOST)
        self.hook("inspect-stdout", "{}")
        self.assert_fails_closed("not a JSON array of objects")

    def test_inspect_missing_a_listed_id_without_an_error_fails_closed(self):
        self.hook("inspect-stdout", "[]")
        self.assert_fails_closed("docker inspect returned 0 container(s) + 0 vanished for 6 listed ID(s)")

    def test_vanished_ids_parser(self):
        listed = {"c" * 64, "d" * 64}
        ok = "error: no such object: " + "c" * 64
        self.assertEqual(rbgc.vanished_ids(ok + "\n\n", listed), ["c" * 64])
        self.assertEqual(rbgc.vanished_ids("Error: No such object: " + "c" * 64, listed), ["c" * 64])
        for bad in (
            "",
            "\n",
            ok + "\nerror: something else",
            "error: no such object: " + "e" * 64,
            "error: no such container: " + "c" * 64,
            ok + " trailing",
            "warning: " + ok,
        ):
            self.assertIsNone(rbgc.vanished_ids(bad, listed), bad)


class TestNoDestructiveCommands(unittest.TestCase):
    """Static guard: the code never builds a volume-removing or prune command, and rm never carries a flag."""

    def code_lines(self, path):
        src = open(path, encoding="utf-8").read()
        if path.endswith(".py"):
            src = re.sub(r'""".*?"""', "", src, count=1, flags=re.DOTALL)  # module docstring
        return [ln for ln in src.splitlines() if not ln.lstrip().startswith("#")]

    def test_no_forbidden_tokens(self):
        for f in (HELPER, SH, os.path.join(PKG, "install.sh")):
            for ln in self.code_lines(f):
                if "FORBIDDEN_RM_FLAGS = " in ln:
                    continue
                self.assertNotRegex(
                    ln,
                    r"prune|\brm -v\b|--volumes|\"volume\", \"rm\"|volume rm|\brm -f[^ ]* \$?\w*CONTAINER",
                    f"{os.path.basename(f)}: {ln}",
                )
                self.assertNotRegex(ln, r'"-v"|"-f"|"--force"', f"{os.path.basename(f)}: {ln}")

    def test_wrapper_and_installer_never_call_docker_rm(self):
        for f in (SH, os.path.join(PKG, "install.sh")):
            for ln in self.code_lines(f):
                self.assertNotRegex(ln, r"docker\s+(rm|container\s+rm|volume)", f"{os.path.basename(f)}: {ln}")

    def test_single_rm_call_site(self):
        src = open(HELPER, encoding="utf-8").read()
        self.assertEqual(len(re.findall(r'\["rm", ', src)), 1)
        self.assertIn('argv = d + ["rm", c["name"]]', src)


if __name__ == "__main__":
    unittest.main()
