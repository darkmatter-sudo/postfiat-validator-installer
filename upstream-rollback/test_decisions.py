#!/usr/bin/env python3
"""Offline decision tests for the rollback / return-to-rolling blocks of validator guide section 10.

Usage: python3 -I test_decisions.py GUIDE WORKDIR
GUIDE   a guide copy (content/validator-setup.md) with the split return-to-rolling blocks.
WORKDIR an empty or new directory on an exec-capable filesystem (the docker shim runs from it).

The three blocks are cut from GUIDE by a marker line each and run unchanged with bash, except the rollback block's
placeholder `REC=pre-upgrade-YYYYMMDDTHHMMSSZ.txt`, which is set to the case's record file. A `docker` shim first in
PATH passes `docker compose config` to the real Docker CLI (it only renders the files; no daemon objects are created),
records `docker compose pull` / `up` instead of running them, and answers `docker inspect postfiatd` with the case's
running image ID. No container, image or network is created or pulled.
Each case asserts the exact pull/up calls, the override file bytes and the decisive output lines.
Exit 0 = every case passed.
"""

import hashlib
import os
import pathlib
import re
import shutil
import subprocess
import sys

START = "## 10. Upgrade Procedure After Fresh Install\n"
FENCE = re.compile(r"^```bash\n(.*?)^```\n", re.DOTALL | re.MULTILINE)
MARKERS = {
    "rollback": "REC=pre-upgrade-YYYYMMDDTHHMMSSZ.txt",
    "remove": "rm docker-compose.override.yml",
    "check": "*-light-latest)",
}
COMPOSE = """services:
  postfiatd:
    image: agtipft/postfiatd:${NETWORK:-devnet}-light-latest
    restart: unless-stopped
"""
DIGEST = "agtipft/postfiatd@sha256:" + "ab" * 32
REC_ID = "sha256:" + "11" * 32
OTHER_ID = "sha256:" + "22" * 32
OWN = """services:
  postfiatd:
    restart: always
    environment:
      FOO: "1"
"""
OWN_IMAGE = """services:
  postfiatd:
    image: agtipft/postfiatd:testnet-light-1.0.4
    restart: always
"""
CREATED = f"services:\n  postfiatd:\n    image: {DIGEST}\n"
SHIM = """#!/bin/bash
if [ "$1" = compose ]; then
  case "$2" in
    config) exec "$REAL_DOCKER" "$@" ;;
    pull | up) echo "compose $2" >> "$SHIM_LOG"; exit 0 ;;
  esac
fi
if [ "$1" = inspect ] && [ "$2" = postfiatd ]; then printf '%s\\n' "$FAKE_RUN_ID"; exit 0; fi
echo "shim: unexpected docker $*" >&2
exit 99
"""


def blocks(guide):
    text = pathlib.Path(guide).read_text()
    if text.count(START) != 1:
        sys.exit("section 10 must appear exactly once")
    a = text.index(START)
    sec = text[a : text.index("\n## ", a + len(START)) + 1]
    found = {}
    for name, marker in MARKERS.items():
        hits = [b for b in FENCE.findall(sec) if marker in b]
        if len(hits) != 1:
            sys.exit(f"block {name}: marker {marker!r} in {len(hits)} bash blocks (want 1)")
        found[name] = hits[0]
    return found


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()[:12] if p.exists() else "absent"


class Case:
    def __init__(self, root, shimdir, name):
        self.dir = root / re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")
        self.dir.mkdir()
        (self.dir / "docker-compose.yml").write_text(COMPOSE)
        self.log = self.dir / "calls.log"
        self.log.write_text("")
        self.shimdir = shimdir
        self.ov = self.dir / "docker-compose.override.yml"

    def record(self, image_id=REC_ID, digest=DIGEST):
        rec = self.dir / "pre-upgrade-20261201T000000Z.txt"
        rec.write_text(f"image_id={image_id}\nrepo_digest={digest}\n")
        return rec.name

    def run(self, script, run_id=OTHER_ID):
        env = {
            "PATH": f"{self.shimdir}:{os.environ['PATH']}",
            "POSTFIATD_DIR": str(self.dir),
            "SHIM_LOG": str(self.log),
            "REAL_DOCKER": shutil.which("docker"),
            "FAKE_RUN_ID": run_id,
            "HOME": str(self.dir),
            "LC_ALL": "C",
        }
        p = subprocess.run(["bash", "-c", script], check=False, cwd=self.dir, env=env, capture_output=True, text=True, timeout=60)
        return p.stdout + p.stderr

    def calls(self):
        return self.log.read_text().split()


def main(argv):
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    b = blocks(argv[1])
    # absolute: the blocks cd into POSTFIATD_DIR, and a relative PATH entry would then miss the shim
    root = pathlib.Path(argv[2]).resolve()
    root.mkdir(parents=True, exist_ok=True)
    shimdir = root / "shim"
    shimdir.mkdir()
    (shimdir / "docker").write_text(SHIM)
    (shimdir / "docker").chmod(0o755)
    # self-check before any case: from inside a case dir, after cd "$POSTFIATD_DIR", docker must be the shim
    probe = Case(root, shimdir, "selfcheck").run('cd "$POSTFIATD_DIR" && command -v docker && docker compose pull')
    if probe.splitlines()[:1] != [str(shimdir / "docker")] or (root / "selfcheck" / "calls.log").read_text() != "compose pull\n":
        print(f"ERROR docker shim not used: {probe!r}")
        return 2
    print("docker shim self-check: after cd, docker resolves to the shim and pull is only recorded")
    for name, body in b.items():
        print(f"block {name}: {len(body.splitlines())} lines sha256 {hashlib.sha256(body.encode()).hexdigest()}")
    fails = 0

    def check(case, cond, what):
        nonlocal fails
        print(f"  {'ok  ' if cond else 'FAIL'} {what}")
        fails += 0 if cond else 1

    def rollback(c, rec, run_id):
        return c.run(b["rollback"].replace(MARKERS["rollback"], f"REC={rec}"), run_id)

    print("== R1 rollback, no override: pin written, up, IDs match")
    c = Case(root, shimdir, "R1")
    out = rollback(c, c.record(), REC_ID)
    print(out.rstrip())
    check(c, c.ov.read_text() == CREATED, "override = the 3-line digest pin")
    check(c, c.calls() == ["compose", "up"], f"calls {c.calls()} == compose up")
    check(c, DIGEST in out and "running the recorded image" in out, "config shows the digest; IDs match")

    print("== R2 rollback, own override (restart + environment): left alone, no up, IDs differ")
    c = Case(root, shimdir, "R2")
    c.ov.write_text(OWN)
    before = sha(c.ov)
    out = rollback(c, c.record(), OTHER_ID)
    print(out.rstrip())
    check(c, sha(c.ov) == before, f"override bytes unchanged ({before})")
    check(c, c.calls() == [], "no pull/up")
    check(c, "left unchanged" in out and "running the recorded image" not in out, "says left unchanged; no match")

    print("== R3 rerun after a successful rollback: override exists, IDs already match -> nothing to edit")
    c = Case(root, shimdir, "R3")
    c.ov.write_text(CREATED)
    before = sha(c.ov)
    out = rollback(c, c.record(), REC_ID)
    print(out.rstrip())
    check(c, sha(c.ov) == before and c.calls() == [], "file unchanged, no pull/up")
    check(c, "running the recorded image" in out, "IDs match on the rerun")

    print("== R4 control: both IDs empty never count as a match")
    c = Case(root, shimdir, "R4")
    c.ov.write_text(OWN)
    out = rollback(c, c.record(image_id=""), "")
    print(out.rstrip())
    check(c, "running the recorded image" not in out, "no match line for two empty IDs")

    print("== R5 record without repo_digest, no override: nothing changed")
    c = Case(root, shimdir, "R5")
    out = rollback(c, c.record(digest=""), OTHER_ID)
    print(out.rstrip())
    check(c, not c.ov.exists() and c.calls() == [], "no override written, no pull/up")
    check(c, "nothing changed" in out, "says nothing changed")

    print("== T1 return, override created by this procedure: remove block, then check -> pull + up")
    c = Case(root, shimdir, "T1")
    c.ov.write_text(CREATED)
    out = c.run(b["remove"]) + c.run(b["check"])
    print(out.rstrip())
    check(c, not c.ov.exists(), "override removed")
    check(c, c.calls() == ["compose", "pull", "compose", "up"], f"calls {c.calls()} == pull, up")
    check(c, "postfiatd image: agtipft/postfiatd:devnet-light-latest" in out, "effective image is the rolling tag")

    for tag, own, edit in (
        ("T2", OWN, lambda s: s.replace("  postfiatd:\n", f"  postfiatd:\n    image: {DIGEST}\n", 1)),
        ("T3", OWN_IMAGE, lambda s: re.sub(r"(?m)^    image: .*$", f"    image: {DIGEST}", s, count=1)),
    ):
        pulls = tag == "T2"
        print(f"== {tag} return, own override {'(restart + environment)' if pulls else 'with its own image: line'}:"
              " manual steps 1-2, then restore the saved copy and check")
        c = Case(root, shimdir, tag)
        c.ov.write_text(own)
        c.run("cp docker-compose.override.yml docker-compose.override.yml.before-rollback")  # step 1 as written
        c.ov.write_text(edit(c.ov.read_text()))  # step 2: the pin
        check(c, DIGEST in c.ov.read_text() and c.ov.read_text().count("image:") == 1, "pinned, one image: line")
        out = c.run("mv docker-compose.override.yml.before-rollback docker-compose.override.yml") + c.run(b["check"])
        print(out.rstrip())
        check(c, c.ov.read_text() == own, "restored override == original bytes")
        if pulls:
            check(c, c.calls() == ["compose", "pull", "compose", "up"], f"calls {c.calls()} == pull, up")
        else:
            check(c, c.calls() == [], "own non-rolling image: no pull/up")
            check(c, "not the -light-latest tag" in out and "testnet-light-1.0.4" in out, "stops and names the image")

    print("== T4 control (review): own image: line replaced by the pin, then only the pin line deleted")
    c = Case(root, shimdir, "T4")
    pinned = re.sub(r"(?m)^    image: .*$", f"    image: {DIGEST}", OWN_IMAGE, count=1)
    deleted = "".join(line for line in pinned.splitlines(True) if DIGEST not in line)
    check(c, deleted != OWN_IMAGE, "deleting the pin line does not restore the original (the copy is needed)")

    print("== T5 control: pin left in place -> check stops before pull/up")
    c = Case(root, shimdir, "T5")
    c.ov.write_text(CREATED)
    out = c.run(b["check"])
    print(out.rstrip())
    check(c, c.calls() == [] and "not the -light-latest tag" in out, "no pull/up, says why")

    print("== T6 self-review: override that does not render (bad YAML) -> check stops before pull/up")
    c = Case(root, shimdir, "T6")
    c.ov.write_text("services:\n  postfiatd:\n    image: [unclosed\n")
    out = c.run(b["check"])
    print(out.rstrip())
    check(c, c.calls() == [] and "not the -light-latest tag" in out, "no pull/up when the image cannot be read")

    print(f"RESULT: {'PASS' if fails == 0 else 'FAIL'} - {fails} failed check(s)")
    return 0 if fails == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
