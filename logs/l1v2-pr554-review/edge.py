#!/usr/bin/env python3
"""Edge cases for postfiatl1v2 PR #554 (crates/state_engine) on throwaway temp dirs.

Runs inside the throwaway rust:1.95.0-bookworm container (review-run.sh), as a non-root
user, with /small = 24 MiB tmpfs and /acks = separate tmpfs for acknowledgements.
Every case prints BEFORE / ACTION / AFTER with full heights, ids, roots, CURRENT and
manifest values from the harness binary, then EXPECTED vs ACTUAL and MATCH/MISMATCH.

  a  SIGKILL inside each storage transition of submission, creation and checkpoint
     (engine I/O hook), plus timer SIGKILLs of a busy writer; independent replay root
  b  truncated WAL: final record, earlier record, interior closed segment, archive
  c  single-bit flips: WAL (interior and final record), rows, manifest, CURRENT,
     GENESIS, archive; then the byte is restored
  d  read-only storage (permissions); review-run.sh adds a read-only bind mount
  e  ENOSPC on a small tmpfs: journal append, disk reserve, checkpoint, reopen space
  f  two processes: open while held, write while held, simultaneous create

Usage: edge.py --bin /b/pr554-edge --work DIR --small /small --acks /acks
"""
import argparse
import os
import re
import shutil
import signal
import subprocess
import time

A = argparse.ArgumentParser()
A.add_argument("--bin", required=True)
A.add_argument("--work", required=True)
A.add_argument("--small", required=True)
A.add_argument("--acks", required=True)
ARGS = A.parse_args()
BIN, WORK = ARGS.bin, ARGS.work
RESULTS = []
SEQ = [0]


def run(*args, env=None, show=True):
    e = dict(os.environ)
    e.update(env or {})
    p = subprocess.run([BIN, *map(str, args)], capture_output=True, text=True, env=e)
    lines = p.stdout.splitlines()
    if show:
        shown = [l for l in lines if not l.startswith("ACK ")]
        acks = [l for l in lines if l.startswith("ACK ")]
        if acks:
            shown.insert(0, f"({len(acks)} ACK lines; last: {acks[-1]})")
        for l in shown:
            print("  |", l)
        print(f"  | exit={p.returncode} {'(SIGKILL)' if p.returncode == -signal.SIGKILL else ''}".rstrip())
        for l in p.stderr.splitlines()[-3:]:
            print("  | stderr:", l)
    return p.returncode, "\n".join(lines)


def kv(text, key):
    m = re.search(rf"\b{key}=(\S+)", text)
    return m.group(1) if m else None


def fresh(name):
    SEQ[0] += 1
    d = os.path.join(WORK, f"{SEQ[0]:02d}-{name}")
    ack = os.path.join(ARGS.acks, f"{SEQ[0]:02d}-{name}.ack")
    return os.path.join(d, "store"), ack


def mkparent(store):
    os.makedirs(os.path.dirname(store), exist_ok=True)


def before(store, ack, env=None):
    """Height/root of the untouched store, read from a copy (open may repair)."""
    copy = store + ".before"
    shutil.copytree(store, copy, symlinks=True)
    print("  BEFORE (fresh open of a copy):")
    _, t = run("inspect", copy, ack, env=env)
    shutil.rmtree(copy)
    return t


def after(store, ack, env=None):
    print("  AFTER (fresh process open):")
    return run("inspect", store, ack, env=env)[1]


def verdict(case, expected, actual, ok):
    RESULTS.append((case, ok))
    print(f"  EXPECTED: {expected}")
    print(f"  ACTUAL:   {actual}")
    print(f"RESULT {case}: {'MATCH' if ok else 'MISMATCH'}")
    print()


def healthy(t, lo, hi):
    """Open ok, height in [lo, hi], independent root and every row equal, CURRENT = sha256(manifest)."""
    h = kv(t, "recovered_h") or kv(t, "height")
    return ("OPEN_OK" in t and h is not None and lo <= int(h) <= hi and "root_match=True" in t.replace("true", "True")
            and "row_value_mismatches=0" in t and "sha256_matches_CURRENT=true" in t)


def last_ack(ack):
    try:
        lines = open(ack).read().split()
        return int(lines[-2]) if lines else 0
    except FileNotFoundError:
        return 0


def tree(t):
    m = re.search(r"tree_sha256=(\S+)", t)
    return m.group(1) if m else None


def files(store):
    return run("files", store, show=False)[1]


# ---------------------------------------------------------------- a. SIGKILL
def kill_case(case, phase, event, nth, target, every):
    store, ack = fresh(case)
    mkparent(store)
    env = {"KILL_AT": f"{event}:{nth}", "KILL_PHASE": phase, "CKPT_EVERY": str(every)}
    print(f"CASE {case}: SIGKILL at engine event \"{event}\" occurrence {nth} ({phase} phase), "
          f"writer target {target}, checkpoint every {every}")
    print("  ACTION:")
    rc, t = run("write", store, ack, target, env=env)
    acked = last_ack(ack)
    cut_before = max([int(x) for x in re.findall(r"^CKPT h=(\d+)", t, re.M)] or [0])
    killed = rc == -signal.SIGKILL
    if not os.path.exists(store):
        # killed inside Engine::create before the store directory was published
        leftovers = sorted(os.listdir(os.path.dirname(store)))
        print(f"  AFTER: store directory absent; parent holds {leftovers}")
        print("  RESUME (create again + write):")
        rc2, t2 = run("write", store, ack, 4, env={"CKPT_EVERY": "0"})
        a = after(store, ack)
        verdict(case, "killed inside create: no store published, create succeeds afterwards and reaches 4",
                f"killed={killed} store_absent=True resume_exit={rc2} after={'healthy h=4' if healthy(a, 4, 4) else 'NOT healthy'}",
                killed and rc2 == 0 and healthy(a, 4, 4))
        return
    a = after(store, ack)
    h = int(kv(a, "recovered_h") or -1)
    cut = int(kv(a, "checkpoint_h") or -1)
    ok = killed and healthy(a, acked, acked + 1) and ("id_equals_last_ack=false" not in a)
    cut_ok = cut in (cut_before, cut_before + every) if phase == "ckpt" else True
    print("  RESUME (same writer to target, then fresh open):")
    rc2, _ = run("write", store, ack, target, env={"CKPT_EVERY": str(every)})
    a2 = after(store, ack)
    ok2 = rc2 == 0 and healthy(a2, target, target)
    verdict(case,
            f"killed; reopen keeps every acked height (acked={acked}), at most one complete unacked record, "
            f"independent root equal, CURRENT = sha256(manifest)"
            + (f", cut in {{{cut_before},{cut_before + every}}}" if phase == "ckpt" else "")
            + f"; writer resumes to {target}",
            f"killed={killed} recovered_h={h} acked={acked} cut={cut} healthy={healthy(a, acked, acked + 1)} "
            f"resume_exit={rc2} final_healthy={ok2}",
            ok and cut_ok and ok2)


def timer_kill(case, delay):
    store, ack = fresh(case)
    mkparent(store)
    print(f"CASE {case}: SIGKILL from the driver after {delay:.1f} s of a busy writer (checkpoint every 4)")
    print("  ACTION:")
    p = subprocess.Popen([BIN, "write", store, ack, "100000000"], env=dict(os.environ, CKPT_EVERY="4"),
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(delay)
    p.send_signal(signal.SIGKILL)
    o, _ = p.communicate()
    lines = o.splitlines()
    print(f"  | {sum(1 for l in lines if l.startswith('ACK '))} ACK lines, {sum(1 for l in lines if l.startswith('CKPT '))} CKPT lines; last: {lines[-1] if lines else '-'}")
    print(f"  | exit={p.returncode}")
    acked = last_ack(ack)
    a = after(store, ack)
    target = acked + 6
    print("  RESUME (writer to acked+6, then fresh open):")
    rc2, _ = run("write", store, ack, target, env={"CKPT_EVERY": "4"})
    a2 = after(store, ack)
    verdict(case, f"reopen keeps every acked height (acked={acked}) with at most one extra, root equal; resumes to {target}",
            f"exit={p.returncode} recovered_h={kv(a, 'recovered_h')} healthy={healthy(a, acked, acked + 1)} "
            f"resume_exit={rc2} final_healthy={healthy(a2, target, target)}",
            p.returncode == -signal.SIGKILL and healthy(a, acked, acked + 1) and rc2 == 0 and healthy(a2, target, target))


# ---------------------------------------------------------------- b/c. damage
def build(case, n, every=0, env=None):
    store, ack = fresh(case)
    mkparent(store)
    e = {"CKPT_EVERY": str(every)}
    e.update(env or {})
    rc, t = run("write", store, ack, n, env=e, show=False)
    assert rc == 0, t
    ends = {int(h): int(w) for h, w in re.findall(r"^ACK h=(\d+) id=\S+ wal_end=(\d+)", t, re.M)}
    return store, ack, ends


def damage_case(case, store, ack, path, mutate, expected, check, restore=None):
    b = before(store, ack)
    f0 = files(store)
    full = os.path.join(store, path)
    data = open(full, "rb").read()
    desc = mutate(full, data)
    print(f"  ACTION: {path}: {desc}")
    damaged = files(store)
    a = after(store, ack)
    unchanged = tree(damaged) == tree(files(store))
    ok = check(a, b, unchanged)
    extra = ""
    if restore:
        with open(full, "wb") as f:
            f.write(data)
        print(f"  RESTORE original bytes of {path}:")
        r = after(store, ack)
        extra = f" restored_open_healthy={healthy(r, int(kv(b, 'height')), int(kv(b, 'height')))}"
        ok = ok and healthy(r, int(kv(b, "height")), int(kv(b, "height")))
    verdict(case, expected,
            f"{(kv(a, 'kind') and 'OPEN_ERR kind=' + kv(a, 'kind') + ' err=' + a.split('err=', 1)[1].splitlines()[0]) or 'OPEN_OK height=' + str(kv(a, 'height'))}"
            f" files_unchanged_by_open={unchanged} tree_before_damage={tree(f0)[:16]} after_damage={tree(damaged)[:16]}{extra}",
            ok)


def refused(a, b, unchanged):
    return "OPEN_ERR" in a and unchanged


def truncate_to(n):
    def m(full, data):
        with open(full, "r+b") as f:
            f.truncate(n)
        return f"truncated {len(data)} -> {n} bytes"
    return m


def flip(offset):
    def m(full, data):
        off = offset if offset >= 0 else len(data) + offset
        with open(full, "r+b") as f:
            f.seek(off)
            f.write(bytes([data[off] ^ 0x10]))
        return f"bit 0x10 flipped at byte {off} of {len(data)}"
    return m


def main():
    os.makedirs(WORK, exist_ok=True)
    print(f"# harness {BIN}; work {WORK}; uid {os.getuid()}")

    # ---- a. SIGKILL at engine storage transitions
    for ev in ["record encoded", "tree staged", "journal write", "journal append", "journal sync"]:
        kill_case(f"a-submit-{ev.replace(' ', '-')}", "submit", ev, 7, 12, 0)
    for ev, nth in [("store mkdir", 2), ("pointer write", 1), ("pointer rename", 1),
                    ("generation rename", 1), ("origin rename", 1), ("directory sync", 3)]:
        kill_case(f"a-create-{ev.replace(' ', '-')}-{nth}", "submit", ev, nth, 4, 0)
    # one checkpoint at height 8; every event below occurs in it (counts from a TRACE_EVENTS=1 dry run)
    ckpt = [("segment create", 1), ("segment create sync", 1), ("segment switch", 1),
            ("record encoded", 1), ("record encoded", 8), ("buffered file write", 1), ("pack flush", 1),
            ("pack sync", 1), ("archive rename", 1), ("reserve file space", 1), ("pack write", 1),
            ("pack write", 100), ("buffered file write", 2), ("pack flush", 2), ("pack sync", 2),
            ("file write", 1), ("file sync", 1), ("generation rename", 1), ("pointer write", 1),
            ("pointer sync", 1), ("pointer close", 1), ("pointer rename", 1), ("retired unlink", 1)]
    ckpt += [("directory sync", n) for n in range(1, 7)]
    for ev, nth in ckpt:
        kill_case(f"a-ckpt-{ev.replace(' ', '-')}-{nth}", "ckpt", ev, nth, 12, 8)
    for i, delay in enumerate([0.6, 1.2, 2.0]):
        timer_kill(f"a-timer-{i + 1}", delay)

    # ---- b. truncation
    store, ack, ends = build("b-wal", 10)
    print("CASE b1-final-record-minus-1: last WAL record loses its final byte")
    damage_case("b1-final-record-minus-1", store, ack, "wal/0000000000000001", truncate_to(ends[10] - 1),
                f"open ok at height 9 (proper prefix of the final record truncated to the boundary {ends[9]}), root equal",
                lambda a, b, u: healthy(a, 9, 9) and f"0000000000000001:{ends[9]}" in a)
    print("CASE b2-into-record-6: WAL cut in the middle of record 6 (acked 6..9 dropped)")
    mid = (ends[5] + ends[6]) // 2
    damage_case("b2-into-record-6", store, ack, "wal/0000000000000001", truncate_to(mid),
                f"open ok at height 5 (ordinary mode cannot see a shorter valid prefix, spec S13), wal cut back to {ends[5]}",
                lambda a, b, u: healthy(a, 5, 5) and f"0000000000000001:{ends[5]}" in a)
    # interior closed segment: a checkpoint switched segments, then the process died
    store, ack = fresh("b3-interior")
    mkparent(store)
    run("write", store, ack, 12, env={"CKPT_EVERY": "8", "KILL_AT": "segment switch:1", "KILL_PHASE": "ckpt"}, show=False)
    run("write", store, ack, 10, env={"CKPT_EVERY": "0"}, show=False)
    print("CASE b3-interior-segment: closed segment ..01 (heights 1-8, before its cut is installed) loses its last byte")
    sz = os.path.getsize(os.path.join(store, "wal/0000000000000001"))
    damage_case("b3-interior-segment", store, ack, "wal/0000000000000001", truncate_to(sz - 1),
                "open refused (short interior record), no file changed", refused)
    store, ack, ends = build("b4-archive", 10, every=4)
    print("CASE b4-archive-truncated: archive segment ..01 loses its last byte")
    sz = os.path.getsize(os.path.join(store, "archive/0000000000000001"))
    damage_case("b4-archive-truncated", store, ack, "archive/0000000000000001", truncate_to(sz - 1),
                "open refused (archive replay from pinned genesis fails), no file changed", refused)

    # ---- c. bit flips
    for name, rel, off in [("c1-wal-interior-record", "wal/0000000000000009", None),
                           ("c2-wal-final-record", "wal/0000000000000009", -200),
                           ("c3-rows", "ROWS", None), ("c4-manifest", "MANIFEST", 100),
                           ("c5-CURRENT", "CURRENT", 5), ("c6-GENESIS", "GENESIS", 5),
                           ("c7-archive", "archive/0000000000000001", None)]:
        store, ack, ends = build(name, 14, every=8)
        cur = open(os.path.join(store, "CURRENT"), "rb").read().hex()
        rel = {"ROWS": f"gen/{cur}/rows", "MANIFEST": f"gen/{cur}/manifest"}.get(rel, rel)
        if off is None:
            off = (ends[10] + ends[11]) // 2 if rel.startswith("wal") else os.path.getsize(os.path.join(store, rel)) // 2
        print(f"CASE {name}: single bit flip in {rel}")
        damage_case(name, store, ack, rel, flip(off),
                    "open refused, no file changed; after restoring the byte the store opens at 14 with equal root",
                    refused, restore=True)

    # ---- d. read-only storage (permissions; non-root uid)
    store, ack, _ = build("d1-readonly", 6, every=4)
    print("CASE d1-readonly-perms: chmod -R a-w on the store, then open and write")
    b = before(store, ack)
    subprocess.run(["chmod", "-R", "a-w", store], check=True)
    f0 = files(store)
    print("  ACTION: chmod -R a-w; open:")
    a = after(store, ack)
    print("  ACTION: write to 8:")
    rcw, tw = run("write", store, ack, 8)
    f1 = files(store)
    subprocess.run(["chmod", "-R", "u+w", store], check=True)
    print("  RESTORE: chmod -R u+w:")
    r = after(store, ack)
    verdict("d1-readonly-perms", "open and write refused with PermissionDenied, nothing changed; open ok at 6 after chmod u+w",
            f"open={'OPEN_ERR ' + str(kv(a, 'kind')) if 'OPEN_ERR' in a else 'OPEN_OK'} write_exit={rcw} write={kv(tw, 'kind')} "
            f"unchanged={tree(f0) == tree(f1)} restored_healthy={healthy(r, 6, 6)}",
            "OPEN_ERR" in a and rcw != 0 and tree(f0) == tree(f1) and healthy(r, 6, 6))
    # leave a store for review-run.sh's read-only bind-mount case
    build("d2-rostore", 6, every=4)

    # ---- e. ENOSPC on a 24 MiB tmpfs that also holds a 12 MiB ballast file (freed after the failure)
    def small(case):
        d = os.path.join(ARGS.small, case)
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(d)
        return os.path.join(d, "store"), os.path.join(ARGS.acks, case + ".ack")

    def ballast(path, size):
        with open(path, "wb") as f:
            f.write(b"\0" * size)

    def free():
        st = os.statvfs(ARGS.small)
        return st.f_bavail * st.f_frsize

    def archived(store):
        d = os.path.join(store, "archive")
        return sum(os.path.getsize(os.path.join(d, n)) for n in os.listdir(d))

    for case, env, expect in [
        ("e1-enospc-journal", {"RESERVE": "0", "BIG": "262144", "CKPT_EVERY": "0"},
         "a submit fails (StorageFull/ENOSPC); a fresh open (disk still full) keeps every acked height, any partial record is cut, root equal"),
        ("e2-disk-reserve", {"RESERVE": "4194304", "BIG": "262144", "CKPT_EVERY": "0"},
         "submit refused by the 4 MiB reserve (StorageFull) before writing (wal_end unchanged); a fresh open keeps the acked height, root equal"),
        ("e3-enospc-checkpoint", {"RESERVE": "0", "BIG": "131072", "CKPT_EVERY": "4"},
         "a submit or checkpoint fails (StorageFull); no acked height or installed generation is lost: after the ballast is freed "
         "a fresh open is at the acked height, CURRENT = sha256(manifest), root equal")]:
        store, ack = small(case)
        bal = os.path.join(os.path.dirname(store), "ballast")
        ballast(bal, 12 << 20)
        print(f"CASE {case}: 24 MiB tmpfs with a 12 MiB ballast file, RESERVE={env['RESERVE']} BIG={env['BIG']} CKPT_EVERY={env['CKPT_EVERY']}")
        print("  ACTION:")
        rc, t = run("write", store, ack, 100000, env=env)
        print(f"  | tmpfs free after failure: {free()} bytes; archive bytes {archived(store)}")
        acked = last_ack(ack)
        err = kv(t, "kind")
        ends = re.findall(r"wal_end=(\d+)", t)
        print("  AFTER, disk still full (fresh process open):")
        a = after(store, ack, env=env)
        os.remove(bal)
        print(f"  AFTER, ballast removed, {free()} bytes free (fresh process open):")
        a2 = after(store, ack, env=env)
        if case == "e3-enospc-checkpoint":
            ok = rc in (3, 4) and err == "StorageFull" and ("OPEN_ERR kind=StorageFull" in a or healthy(a, acked, acked)) and healthy(a2, acked, acked)
        else:
            ok = rc == 3 and err == "StorageFull" and healthy(a, acked, acked) and healthy(a2, acked, acked)
        if case == "e2-disk-reserve":
            ok = ok and len(ends) >= 2 and ends[-1] == ends[-2]
        verdict(case, expect, f"write_exit={rc} kind={err} acked={acked} open_while_full={'OPEN_ERR ' + str(kv(a, 'kind')) if 'OPEN_ERR' in a else 'OPEN_OK h=' + str(kv(a, 'recovered_h'))} "
                f"open_after_free=h={kv(a2, 'recovered_h')} healthy={healthy(a2, acked, acked)} last_wal_end={ends[-2:] if ends else '-'}", ok)
        shutil.rmtree(os.path.dirname(store))

    # e4: ordinary reopen re-executes the archive into a scratch file in the store directory;
    # bisect the free space a fresh open needs and compare it with the replayed WAL record bytes
    store, ack = small("e4-reopen-space")
    env0 = {"RESERVE": "0", "BIG": "131072", "CKPT_EVERY": "4"}
    rc, t = run("write", store, ack, 40, env=env0, show=False)
    arch = archived(store)
    ends = {int(h): int(w) for h, w in re.findall(r"^ACK h=(\d+) id=\S+ wal_end=(\d+)", t, re.M)}
    records = sum(ends[h] for h in range(4, 41, 4))  # each segment holds 4 records, cut at every 4th height
    bal = os.path.join(os.path.dirname(store), "ballast")
    print(f"CASE e4-reopen-space: store at 40 (write exit {rc}), cut 40, archive {arch} bytes, "
          f"replayed WAL record bytes {records}; bisect the free space a fresh open needs (RESERVE=0)")

    def set_free(target):
        ballast(bal, 0)
        ballast(bal, max(free() - target, 0))
        return free()

    def open_with_free(target):
        f = set_free(target)
        _, x = run("inspect", store, ack, env=env0, show=False)
        os.remove(bal)
        return f, x

    top, x = open_with_free(1 << 40)
    print(f"  | free={top}: {'OPEN_OK' if 'OPEN_OK' in x else x.splitlines()[0]}")
    lo, hi = 0, top
    while hi - lo > 65536:
        mid = (lo + hi) // 2
        f, x = open_with_free(mid)
        good = "OPEN_OK" in x
        print(f"  | free={f}: {'OPEN_OK' if good else x.splitlines()[0]}")
        if good:
            hi = f
        else:
            lo = f
    f = set_free(lo)
    unchanged_before = tree(files(store))
    print(f"  ACTION: fresh open with {f} bytes free (just below the threshold):")
    a = after(store, ack, env=env0)
    unchanged = unchanged_before == tree(files(store))
    os.remove(bal)
    print(f"  | threshold: refused at {lo} bytes free, opened at {hi}; replayed record bytes {records}; archive {arch}")
    cut40 = re.search(r"^CKPT h=40 CURRENT=(\S+)", t, re.M).group(1)
    id40 = re.search(r"^ACK h=40 id=(\S+)", t, re.M).group(1)
    f = set_free(lo)
    print(f"  ACTION: fresh open with {f} bytes free and a trusted Anchor(40, tip id, CURRENT) taken from the writer's output:")
    a3 = after(store, ack, env=dict(env0, ANCHOR=f"40:{id40}:{cut40}"))
    os.remove(bal)
    f = set_free(hi)
    print(f"  ACTION: fresh open with {f} bytes free:")
    a2 = after(store, ack, env=env0)
    os.remove(bal)
    verdict("e4-reopen-space", "ordinary reopen (full replay from genesis, S12) needs free space of about the replayed WAL record "
            "bytes of the whole history (scratch file); below that it refuses with StorageFull and changes nothing, above it opens at 40; "
            "with a trusted anchor (no archive replay) it opens at 40 below the threshold",
            f"below={'OPEN_ERR ' + str(kv(a, 'kind')) if 'OPEN_ERR' in a else 'OPEN_OK'} unchanged={unchanged} "
            f"threshold_bytes={lo}..{hi} records={records} archive={arch} ratio_to_records={hi / records:.3f} "
            f"above={'healthy h=40' if healthy(a2, 40, 40) else 'NOT healthy'} anchored_below={'healthy h=40' if healthy(a3, 40, 40) else 'NOT healthy'}",
            "OPEN_ERR kind=StorageFull" in a and unchanged and healthy(a2, 40, 40) and records * 0.9 <= hi <= records * 1.1 + 65536
            and healthy(a3, 40, 40))
    shutil.rmtree(os.path.dirname(store))

    # ---- f. two processes
    store, ack, _ = build("f1-held", 5)
    print("CASE f1-open-while-held: process A holds the writer; B opens, then writes; B opens after A exits")
    holder = subprocess.Popen([BIN, "hold", store, "6"], stdout=subprocess.PIPE, text=True)
    print("  | A:", holder.stdout.readline().strip())
    f0 = files(store)
    print("  ACTION B open:")
    _, bo = run("inspect", store, ack)
    print("  ACTION B write to 7:")
    rcw, bw = run("write", store, ack, 7)
    f1 = files(store)
    print("  | A:", holder.communicate()[0].strip(), f"exit={holder.returncode}")
    a = after(store, ack)
    verdict("f1-open-while-held", "B open and B write refused (WouldBlock) while A holds; nothing changed; B opens at 5 after A exits",
            f"B_open={kv(bo, 'kind')} B_write_exit={rcw} B_write={kv(bw, 'kind')} unchanged={tree(f0) == tree(f1)} after_A={healthy(a, 5, 5)}",
            kv(bo, "kind") == "WouldBlock" and kv(bw, "kind") == "WouldBlock" and tree(f0) == tree(f1) and healthy(a, 5, 5))
    print("CASE f2-simultaneous-create: two processes create the same new store, 10 trials")
    good = 0
    for i in range(10):
        store, ack = fresh(f"f2-race-{i}")
        mkparent(store)
        ps = [subprocess.Popen([BIN, "create", store], stdout=subprocess.PIPE, text=True) for _ in range(2)]
        outs = [p.communicate()[0].strip() for p in ps]
        _, a = run("inspect", store, show=False)
        one = sorted(o.split()[0] for o in outs) == ["CREATE_ERR", "CREATE_OK"] or outs.count("CREATE_OK") == 1
        print(f"  | trial {i}: {outs} -> open {'OPEN_OK height=' + str(kv(a, 'height')) if 'OPEN_OK' in a else a.splitlines()[0]}")
        good += one and healthy(a, 0, 0)
    verdict("f2-simultaneous-create", "each trial: exactly one CREATE_OK, the other refused; the store opens at height 0",
            f"{good}/10 trials as expected", good == 10)

    matched = sum(ok for _, ok in RESULTS)
    print(f"RESULT edge cases: {matched}/{len(RESULTS)} matched")
    for case, ok in RESULTS:
        if not ok:
            print(f"MISMATCH {case}")


main()
