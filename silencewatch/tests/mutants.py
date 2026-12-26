#!/usr/bin/env python3
"""Single-site mutants of silencewatch.py, each with the test that must kill it.
Run from the repo root: python3 -I silencewatch/tests/mutants.py   (exit 0 only if every mutant is killed by its test)
Each mutant replaces one text that must occur exactly once in silencewatch.py, writes the copy to a temp folder,
and runs pytest with SILENCEWATCH_PY pointing at it: first the named killing test alone, then the whole suite."""

import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "silencewatch.py")
T = "silencewatch/tests/test_silencewatch.py::"
MUTANTS = [
    (
        "M01",
        "regex no longer anchored at the end",
        'f"^(?:{self.value})$"',
        'f"^(?:{self.value})"',
        "test_regex_anchored_both_ends",
    ),
    (
        "M02",
        "absent isEqual read as false",
        'raw.get("isEqual", True)',
        'raw.get("isEqual", False)',
        "test_isequal_absent_means_true",
    ),
    (
        "M03",
        "absent label is not the empty string",
        'labels.get(self.name, "")',
        'labels.get(self.name, "<absent>")',
        "test_absent_label_is_empty_string",
    ),
    (
        "M04",
        "negative matchers (!=, !~) not negated",
        "return hit if self.equal else not hit",
        "return hit",
        "test_not_regex",
    ),
    (
        "M05",
        "unknown rule label treated as a non-match",
        "        return MAYBE\n",
        "        return NO\n",
        "test_host_only_silence_is_broad_and_page_but_not_watchdog",
    ),
    (
        "M06",
        "LONG at exactly the limit",
        "if ends - starts > max_duration:",
        "if ends - starts >= max_duration:",
        "test_long_boundary",
    ),
    (
        "M07",
        "NO_REASON boundary off by one",
        "if len(comment) < min_comment:",
        "if len(comment) <= min_comment:",
        "test_no_reason_boundary",
    ),
    (
        "M08",
        "BROAD needs one rule more",
        "if len(covered) >= broad_rules:",
        "if len(covered) > broad_rules:",
        "test_broad_boundary",
    ),
    (
        "M09",
        "PAGE ignores the page label",
        "if any(st.get(page_label[0]) == page_label[1] and",
        "if any(st.get(page_label[0]) != page_label[1] and",
        "test_page_finding_names_the_page_rules",
    ),
    (
        "M10",
        "WATCHDOG from the rule even when the live alert exists",
        "        if live_watchdogs:\n",
        "        if not live_watchdogs:\n",
        "test_watchdog_live_labels_decide",
    ),
    (
        "M11",
        "HIDING from our own match instead of Alertmanager's silencedBy",
        "        if hidden:\n",
        "        if own:\n",
        "test_disagreement_when_alertmanager_differs",
    ),
    (
        "M12",
        "pending/expired silences audited too",
        'if s.get("status", {}).get("state") != "active":',
        'if s.get("status", {}).get("state") == "expired":',
        "test_only_active_silences",
    ),
    (
        "M13",
        "read error still reports up 1",
        "write_atomic(a.textfile, textfile([], a.host, now, False))",
        "write_atomic(a.textfile, textfile([], a.host, now, True))",
        "test_exit_2_unreadable_writes_up_0",
    ),
    (
        "M14",
        "findings exit 0",
        '    return 1 if any(r["findings"] for r in result) else 0\n',
        "    return 0\n",
        "test_exit_1_findings_json_and_textfile",
    ),
]


def pytest(env, target):
    p = subprocess.run(
        [sys.executable, "-m", "pytest", "-q", "-x", "-p", "no:cacheprovider", target],
        check=False,
        env=env,
        capture_output=True,
        text=True,
    )
    return p.returncode, (p.stdout.strip().splitlines() or [""])[-1]


def main():
    with open(SRC) as fh:
        src = fh.read()
    bad = 0
    env0 = dict(os.environ, SILENCEWATCH_PY=os.path.abspath(SRC))
    rc, last = pytest(env0, "silencewatch/tests")
    print(f"BASELINE unmutated suite rc={rc} ({last})")
    if rc != 0:
        return 2
    with tempfile.TemporaryDirectory() as d:
        for mid, what, old, new, test in MUTANTS:
            n = src.count(old)
            if n != 1:
                print(f"MUTANT_RESULT {mid} STALE (text occurs {n}x) - {what}")
                bad += 1
                continue
            path = os.path.join(d, f"{mid}.py")
            with open(path, "w") as fh:
                fh.write(src.replace(old, new))
            env = dict(os.environ, SILENCEWATCH_PY=path)
            rc_t, last_t = pytest(env, T + test)
            rc_s, last_s = pytest(env, "silencewatch/tests")
            ok = rc_t != 0 and rc_s != 0
            bad += not ok
            print(
                f"MUTANT_RESULT {mid} {'KILLED' if ok else 'SURVIVED'} by {test} (named test rc={rc_t}: {last_t}; "
                f"suite rc={rc_s}: {last_s}) - {what}"
            )
    print(f"MUTANTS: {len(MUTANTS) - bad}/{len(MUTANTS)} killed by their named test")
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
