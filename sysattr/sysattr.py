#!/usr/bin/env python3
"""sysattr: read-only attribution of host system (kernel) CPU on a Post Fiat node host.

Samples /proc and the cgroup v2 tree every INTERVAL seconds for DURATION seconds and attributes the
host's kernel CPU (vmstat "sy" = system + irq + softirq ticks of /proc/stat) to processes (utime/stime
of /proc/PID/stat), to systemd units (cpu.stat of their cgroups), and reports process spawn rates per
unit and per parent, NET_RX/NET_TX softirq rates, CPU pressure (PSI) and the docker-proxy vs postfiatd
split. Nothing is written except the JSON report and the optional textfile.

Frames are read with the same code from the live system or from a replay directory
(DIR/frame-NNNN/{proc,cgroup}); the replay mode is what the fixture tests use.
"""

import argparse
import json
import os
import socket
import struct
import sys
import threading
import time

CLK = os.sysconf("SC_CLK_TCK")
CPU_MODES = ("user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal")
FOCUS = ("docker-proxy", "postfiatd")


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def unit_of(cgpath, names):
    """'/system.slice/foo.service/x' -> 'foo.service'; docker scopes -> 'docker:<name>'; '/' -> 'kernel'."""
    parts = [p for p in cgpath.strip().strip("/").split("/") if p]
    if not parts:
        return "kernel"
    if parts[0] == "user.slice":
        unit = parts[-1]
    else:
        unit = parts[1] if len(parts) > 1 else parts[0]
    unit = unit.replace("\\x2d", "-")
    if unit.startswith("docker-") and unit.endswith(".scope"):
        cid = unit[len("docker-") : -len(".scope")]
        return "docker:" + names.get(cid, cid[:12])
    return unit


def parse_pid_stat(text):
    """Return (comm, ppid, utime, stime, starttime) from /proc/PID/stat; comm may hold spaces and ')'."""
    lp, rp = text.index("("), text.rindex(")")
    comm = text[lp + 1 : rp]
    rest = text[rp + 2 :].split()
    # rest[0] = field 3 (state): utime = field 14, stime = field 15, starttime = field 22
    return comm, int(rest[1]), int(rest[11]), int(rest[12]), int(rest[19])


# Process events connector (linux/cn_proc.h): every fork, thread clone and exec, including processes that
# live shorter than one sampling interval. Needs CAP_NET_ADMIN; it only listens.
NETLINK_CONNECTOR, CN_IDX_PROC, CN_VAL_PROC = 11, 1, 1
PROC_CN_MCAST_LISTEN, PROC_CN_MCAST_IGNORE = 1, 2
PROC_EVENT_FORK, PROC_EVENT_EXEC = 0x1, 0x2
NLMSG_DONE = 3


def cn_control(op, nlpid=0):
    payload = struct.pack("=I", op)
    cn = (
        struct.pack("=IIIIHH", CN_IDX_PROC, CN_VAL_PROC, 0, 0, len(payload), 0)
        + payload
    )
    return struct.pack("=IHHII", 16 + len(cn), NLMSG_DONE, 0, 0, nlpid) + cn


def parse_cn(buf):
    """Yield ('fork', parent_tgid, child_pid, child_tgid) / ('exec', pid, tgid) from one datagram."""
    off = 0
    while off + 36 <= len(buf):
        ln = struct.unpack_from("=I", buf, off)[0]
        if ln < 36 or off + ln > len(buf):
            break
        idx, _val, _seq, _ack, dlen, _fl = struct.unpack_from("=IIIIHH", buf, off + 16)
        ev = off + 36
        if idx == CN_IDX_PROC and dlen >= 16:
            what = struct.unpack_from("=I", buf, ev)[0]
            if what == PROC_EVENT_FORK and dlen >= 32:
                _ppid, ptgid, cpid, ctgid = struct.unpack_from("=IIII", buf, ev + 16)
                yield ("fork", ptgid, cpid, ctgid)
            elif what == PROC_EVENT_EXEC and dlen >= 24:
                yield ("exec",) + struct.unpack_from("=II", buf, ev + 16)
        off += (ln + 3) & ~3


class ProcEvents:
    """Counts forks per parent, thread clones per process and execs per unit/comm."""

    def __init__(self, proc, names):
        self.proc, self.names = proc, names
        self.label = {}  # tgid -> "unit/comm"
        self.forks, self.threads, self.execs = {}, {}, {}
        self.nforks = self.nthreads = self.nexecs = self.lost = 0
        self.sock = None
        self.stop = threading.Event()
        self.error = None

    def lookup(self, tgid):
        try:
            comm = read(os.path.join(self.proc, str(tgid), "comm")).strip()
            cg = "/"
            for line in read(os.path.join(self.proc, str(tgid), "cgroup")).splitlines():
                if line.startswith("0::"):
                    cg = line[3:]
            lab = f"{unit_of(cg, self.names)}/{comm}"
        except OSError:
            lab = "(exited before lookup)"
        self.label[tgid] = lab
        return lab

    def handle(self, ev):
        if ev[0] == "fork":
            _, ptgid, cpid, ctgid = ev
            lab = self.label.get(ptgid) or self.lookup(ptgid)
            if cpid == ctgid:
                self.nforks += 1
                self.forks[lab] = self.forks.get(lab, 0) + 1
                self.label[ctgid] = lab
            else:
                self.nthreads += 1
                self.threads[lab] = self.threads.get(lab, 0) + 1
        else:
            self.nexecs += 1
            lab = self.lookup(ev[2])
            self.execs[lab] = self.execs.get(lab, 0) + 1

    def start(self):
        try:
            self.sock = socket.socket(
                socket.AF_NETLINK, socket.SOCK_DGRAM, NETLINK_CONNECTOR
            )
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
            self.sock.bind((0, CN_IDX_PROC))
            self.sock.send(cn_control(PROC_CN_MCAST_LISTEN))
            self.sock.settimeout(0.5)
        except OSError as e:
            self.error = f"proc connector unavailable ({e.strerror or e}); spawns from polling only"
            self.sock = None
            return False
        threading.Thread(target=self.run, daemon=True).start()
        return True

    def run(self):
        while not self.stop.is_set():
            try:
                data = self.sock.recv(65536)
            except TimeoutError:
                continue
            except OSError:
                self.lost += 1  # ENOBUFS: the kernel dropped events
                continue
            for ev in parse_cn(data):
                self.handle(ev)

    def finish(self):
        self.stop.set()
        if self.sock:
            try:
                self.sock.send(cn_control(PROC_CN_MCAST_IGNORE))
            except OSError:
                pass


def read_frame(proc, cgroot, names):
    fr = {"t": float(read(os.path.join(proc, "uptime")).split()[0])}
    for line in read(os.path.join(proc, "stat")).splitlines():
        w = line.split()
        if w and w[0] == "cpu":
            fr["cpu"] = dict(zip(CPU_MODES, (int(x) for x in w[1:9])))
        elif w and w[0] in ("processes", "ctxt"):
            fr[w[0]] = int(w[1])
    fr["softirq"] = {}
    for line in read(os.path.join(proc, "softirqs")).splitlines()[1:]:
        w = line.split()
        if w and w[0] in ("NET_RX:", "NET_TX:"):
            fr["softirq"][w[0][:-1]] = sum(int(x) for x in w[1:])
    fr["psi_some_us"] = None
    try:
        for line in read(os.path.join(proc, "pressure", "cpu")).splitlines():
            if line.startswith("some "):
                fr["psi_some_us"] = int(line.rsplit("total=", 1)[1])
    except OSError:
        pass
    procs = {}
    for d in os.listdir(proc):
        if not d.isdigit():
            continue
        try:
            comm, ppid, ut, st, start = parse_pid_stat(
                read(os.path.join(proc, d, "stat"))
            )
            cg = "/"
            for line in read(os.path.join(proc, d, "cgroup")).splitlines():
                if line.startswith("0::"):
                    cg = line[3:]
        except (OSError, ValueError, IndexError):
            continue  # process exited while being read
        try:
            tids = frozenset(os.listdir(os.path.join(proc, d, "task")))
        except OSError:
            tids = frozenset()
        procs[(int(d), start)] = {
            "comm": comm,
            "ppid": ppid,
            "ut": ut,
            "st": st,
            "unit": unit_of(cg, names),
            "tids": tids,
        }
    fr["procs"] = procs
    fr["bypid"] = {k[0]: v for k, v in procs.items()}
    cgs = {}
    for top in sorted(os.listdir(cgroot)):
        tdir = os.path.join(cgroot, top)
        if not os.path.isdir(tdir):
            continue
        for rel, path in [(top, tdir)] + [
            (top + "/" + c, os.path.join(tdir, c))
            for c in sorted(os.listdir(tdir))
            if os.path.isdir(os.path.join(tdir, c))
        ]:
            try:
                kv = dict(
                    line.split()
                    for line in read(os.path.join(path, "cpu.stat")).splitlines()
                    if line.strip()
                )
                cgs[rel] = (int(kv["user_usec"]), int(kv["system_usec"]))
            except (OSError, KeyError, ValueError):
                continue
    fr["cgroups"] = cgs
    return fr


class Acc:
    """Accumulates deltas between consecutive frames."""

    def __init__(self, names, skip_pids=()):
        self.names = names
        # the analyzer's own PID: its cost is reported once as SELF, never ranked as a contributor
        self.skip_pids = frozenset(skip_pids)
        self.first = self.last = None
        self.proc = {}  # (comm, unit) -> [user ticks, system ticks]
        self.cg = {}  # unit -> [user us, system us]
        # system.slice usage of children that were gone at the end of an interval
        self.exited = [0, 0]
        self.spawn_unit, self.spawn_parent = {}, {}
        self.observed = 0
        self.spawn_thread, self.observed_threads = {}, 0
        self.frames = 0

    def add(self, fr):
        self.frames += 1
        if self.first is None:
            self.first = self.last = fr
            return
        prev = self.last
        for key, p in fr["procs"].items():
            if key[0] in self.skip_pids:
                continue
            old = prev["procs"].get(key)
            du, ds = (
                (p["ut"] - old["ut"], p["st"] - old["st"])
                if old
                else (p["ut"], p["st"])
            )
            a = self.proc.setdefault((p["comm"], p["unit"]), [0, 0])
            a[0] += du
            a[1] += ds
            newt = (
                len(p["tids"] - old["tids"])
                if old
                else max(0, len(p["tids"] - {str(key[0])}))
            )
            if newt:
                tk = f"{p['unit']}/{p['comm']}"
                self.spawn_thread[tk] = self.spawn_thread.get(tk, 0) + newt
                self.observed_threads += newt
            if old is None:
                self.observed += 1
                self.spawn_unit[p["unit"]] = self.spawn_unit.get(p["unit"], 0) + 1
                par = fr["bypid"].get(p["ppid"]) or prev["bypid"].get(p["ppid"])
                pl = f"{par['unit']}/{par['comm']}" if par else f"pid{p['ppid']}(gone)"
                self.spawn_parent[pl] = self.spawn_parent.get(pl, 0) + 1
        live = [0, 0]
        for rel, (u, s) in fr["cgroups"].items():
            ou, os_ = prev["cgroups"].get(rel, (0, 0))
            if "/" in rel:
                unit = unit_of("/" + rel, self.names)
                a = self.cg.setdefault(unit, [0, 0])
                a[0] += u - ou
                a[1] += s - os_
                if rel.startswith("system.slice/"):
                    live[0] += u - ou
                    live[1] += s - os_
        if "system.slice" in fr["cgroups"] and "system.slice" in prev["cgroups"]:
            pu, ps = prev["cgroups"]["system.slice"]
            cu, cs = fr["cgroups"]["system.slice"]
            self.exited[0] += (cu - pu) - live[0]
            self.exited[1] += (cs - ps) - live[1]
        self.last = fr

    def report(self, label, interval, self_ticks, top, events=None):
        a, b = self.first, self.last
        win = b["t"] - a["t"]
        if self.frames < 2 or win <= 0:
            raise SystemExit("sysattr: need at least 2 frames over a positive window")
        cpu = {m: (b["cpu"][m] - a["cpu"][m]) / CLK for m in CPU_MODES}
        total = sum(cpu.values())
        host_sys = cpu["system"] + cpu["irq"] + cpu["softirq"]
        clones = b["processes"] - a["processes"]
        procs = []
        agg = {}
        for (comm, unit), (u, s) in self.proc.items():
            procs.append(
                {"comm": comm, "unit": unit, "user_s": u / CLK, "system_s": s / CLK}
            )
            g = agg.setdefault(comm, [0, 0])
            g[0] += u
            g[1] += s
        procs.sort(key=lambda r: (-r["system_s"], r["comm"], r["unit"]))
        for r in procs:
            r["system_share_pct"] = (
                100.0 * r["system_s"] / host_sys if host_sys else 0.0
            )
        units = [
            {"unit": k, "user_s": u / 1e6, "system_s": s / 1e6}
            for k, (u, s) in self.cg.items()
        ]
        units.append(
            {
                "unit": "(exited system.slice units)",
                "user_s": self.exited[0] / 1e6,
                "system_s": self.exited[1] / 1e6,
            }
        )
        units.sort(key=lambda r: (-r["system_s"], r["unit"]))
        focus = {}
        for name in FOCUS:
            u, s = agg.get(name, (0, 0))
            focus[name] = {
                "user_s": u / CLK,
                "system_s": s / CLK,
                "system_share_pct": 100.0 * (s / CLK) / host_sys if host_sys else 0.0,
            }
        fp = focus["docker-proxy"]["system_s"] + focus["postfiatd"]["system_s"]
        focus["docker_proxy_vs_postfiatd_system_pct"] = (
            100.0 * focus["docker-proxy"]["system_s"] / fp if fp else 0.0
        )

        def ranked(d):
            return [
                {"key": k, "count": n, "per_min": 60.0 * n / win}
                for k, n in sorted(d.items(), key=lambda x: (-x[1], x[0]))
            ]

        if events is not None and events.sock is not None:
            seen = events.nforks + events.nthreads
            spawns = {
                "source": "proc-connector",
                "processes": events.nforks,
                "threads": events.nthreads,
                "execs": events.nexecs,
                "lost_batches": events.lost,
                "by_parent": ranked(events.forks)[:top],
                "threads_by_process": ranked(events.threads)[:top],
                "execs_by_unit": ranked(events.execs)[:top],
            }
        else:
            seen = self.observed + self.observed_threads
            spawns = {
                "source": "poll",
                "note": events.error if events is not None else "replay",
                "processes": self.observed,
                "threads": self.observed_threads,
                "by_parent": ranked(self.spawn_parent)[:top],
                "threads_by_process": ranked(self.spawn_thread)[:top],
            }
        spawns["kernel_clones"] = clones
        spawns["coverage_pct"] = round(100.0 * seen / clones, 2) if clones else 0.0
        spawns["by_unit_poll"] = ranked(self.spawn_unit)[:top]
        psi = None
        if a["psi_some_us"] is not None and b["psi_some_us"] is not None:
            psi = 100.0 * (b["psi_some_us"] - a["psi_some_us"]) / (win * 1e6)
        return {
            "schema": "pft-sysattr/1",
            "label": label,
            "window_seconds": round(win, 2),
            "frames": self.frames,
            "interval_seconds": interval,
            "host": {
                "cpu_seconds": {m: round(v, 2) for m, v in cpu.items()},
                "user_pct": round(100.0 * (cpu["user"] + cpu["nice"]) / total, 2)
                if total
                else 0.0,
                "sys_pct": round(100.0 * host_sys / total, 2) if total else 0.0,
                "kernel_seconds": round(host_sys, 2),
                "clones_per_second": round(clones / win, 3),
                "ctxt_per_second": round((b["ctxt"] - a["ctxt"]) / win, 1),
                "psi_cpu_some_pct": None if psi is None else round(psi, 2),
                "softirq_per_second": {
                    k: round((b["softirq"][k] - a["softirq"].get(k, 0)) / win, 1)
                    for k in sorted(b["softirq"])
                },
            },
            "top_system": [{"rank": i + 1, **r} for i, r in enumerate(procs[:3])],
            "processes": procs[:top],
            "units": units[:top],
            "spawns": spawns,
            "focus": focus,
            "self": {
                "user_s": self_ticks[0] / CLK,
                "system_s": self_ticks[1] / CLK,
                "excluded_pids": sorted(self.skip_pids),
            },
        }


def table(r):
    h, c, s, f = r["host"], r["host"]["cpu_seconds"], r["spawns"], r["focus"]
    irqs = " ".join(f"{k}={v:.1f}" for k, v in h["softirq_per_second"].items())
    out = [
        f"sysattr {r['label']}: window {r['window_seconds']:.0f} s, {r['frames']} frames, interval {r['interval_seconds']} s",
        (
            f"HOST sys_pct={h['sys_pct']:.2f} user_pct={h['user_pct']:.2f} kernel_s={h['kernel_seconds']:.2f} "
            f"(system={c['system']:.2f} irq={c['irq']:.2f} softirq={c['softirq']:.2f}) psi_cpu_some_pct={h['psi_cpu_some_pct']}"
        ),
        f"HOST clones_per_s={h['clones_per_second']:.3f} ctxt_per_s={h['ctxt_per_second']:.1f} softirq_per_s={irqs}",
    ]
    for t in r["top_system"]:
        out.append(
            f"TOP{t['rank']} {t['comm']} [{t['unit']}] system_s={t['system_s']:.2f} user_s={t['user_s']:.2f} "
            f"share_of_kernel_pct={t['system_share_pct']:.2f}"
        )
    out.append(
        f"{'rank':<4} {'process':<28} {'unit':<36} {'system_s':>10} {'user_s':>10} {'share%':>8}"
    )
    for i, p in enumerate(r["processes"], 1):
        out.append(
            f"{i:<4d} {p['comm'][:28]:<28} {p['unit'][:36]:<36} {p['system_s']:>10.2f} {p['user_s']:>10.2f} {p['system_share_pct']:>8.2f}"
        )
    out.append(
        f"{'rank':<4} {'unit (cgroup cpu.stat)':<65} {'system_s':>10} {'user_s':>10}"
    )
    for i, u in enumerate(r["units"], 1):
        out.append(
            f"{i:<4d} {u['unit'][:65]:<65} {u['system_s']:>10.2f} {u['user_s']:>10.2f}"
        )
    out.append(
        f"SPAWNS source={s['source']} processes={s['processes']} threads={s['threads']} execs={s.get('execs', '-')} "
        f"kernel_clones={s['kernel_clones']} coverage_pct={s['coverage_pct']:.2f} lost_batches={s.get('lost_batches', '-')}"
    )
    if s.get("note"):
        out.append(f"SPAWNS note: {s['note']}")
    for kind in ("by_parent", "threads_by_process", "execs_by_unit", "by_unit_poll"):
        for e in s.get(kind, []):
            out.append(
                f"SPAWN {kind} {e['key'][:50]:<50} count={e['count']} per_min={e['per_min']:.2f}"
            )
    for name in FOCUS:
        out.append(
            f"FOCUS {name} system_s={f[name]['system_s']:.2f} user_s={f[name]['user_s']:.2f} "
            f"share_of_kernel_pct={f[name]['system_share_pct']:.2f}"
        )
    out.append(
        f"FOCUS docker_proxy_vs_postfiatd_system_pct={f['docker_proxy_vs_postfiatd_system_pct']:.2f}"
    )
    out.append(
        f"SELF sysattr system_s={r['self']['system_s']:.2f} user_s={r['self']['user_s']:.2f} "
        f"(not ranked; excluded_pids={len(r['self']['excluded_pids'])})"
    )
    return "\n".join(out) + "\n"


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def metrics(r, now):
    h = r["host"]
    m = []

    def fam(name, help_, samples):
        m.extend([f"# HELP {name} {help_}", f"# TYPE {name} gauge"])
        m.extend(f"{name}{lab} {val}" for lab, val in samples)

    fam(
        "pft_sysattr_host_cpu_seconds",
        "Host CPU seconds per /proc/stat mode over the last sysattr window.",
        [(f'{{mode="{k}"}}', v) for k, v in h["cpu_seconds"].items()],
    )
    fam(
        "pft_sysattr_host_sys_ratio",
        "Kernel (system+irq+softirq) share of all CPU time over the window.",
        [("", f"{h['sys_pct'] / 100:.6f}")],
    )
    if h["psi_cpu_some_pct"] is not None:
        fam(
            "pft_sysattr_cpu_pressure_some_ratio",
            "CPU PSI 'some' stall share over the window.",
            [("", f"{h['psi_cpu_some_pct'] / 100:.6f}")],
        )
    fam(
        "pft_sysattr_clones_per_second",
        "Kernel clone/fork rate (/proc/stat processes).",
        [("", h["clones_per_second"])],
    )
    fam(
        "pft_sysattr_softirq_per_second",
        "Network softirq rate summed over CPUs.",
        [(f'{{type="{k}"}}', v) for k, v in h["softirq_per_second"].items()],
    )
    fam(
        "pft_sysattr_process_system_seconds",
        "System CPU seconds of the top processes (by comm and unit).",
        [
            (
                f'{{comm="{esc(p["comm"])}",unit="{esc(p["unit"])}"}}',
                f"{p['system_s']:.2f}",
            )
            for p in r["processes"]
        ],
    )
    fam(
        "pft_sysattr_unit_system_seconds",
        "System CPU seconds per unit cgroup.",
        [(f'{{unit="{esc(u["unit"])}"}}', f"{u['system_s']:.2f}") for u in r["units"]],
    )
    fam(
        "pft_sysattr_spawns_per_minute",
        "New processes per minute by parent (unit/comm of the forking process).",
        [
            (f'{{parent="{esc(e["key"])}"}}', f"{e['per_min']:.2f}")
            for e in r["spawns"]["by_parent"]
        ],
    )
    fam(
        "pft_sysattr_spawn_coverage_ratio",
        "Share of kernel clones the spawn counts saw (1 = proc connector saw all).",
        [("", f"{r['spawns']['coverage_pct'] / 100:.6f}")],
    )
    fam(
        "pft_sysattr_focus_system_share_ratio",
        "Share of host kernel CPU in docker-proxy and postfiatd.",
        [
            (f'{{comm="{n}"}}', f"{r['focus'][n]['system_share_pct'] / 100:.6f}")
            for n in FOCUS
        ],
    )
    fam(
        "pft_sysattr_window_seconds",
        "Length of the last sysattr window.",
        [("", r["window_seconds"])],
    )
    fam(
        "pft_sysattr_last_run_timestamp_seconds",
        "Unix time the last sysattr window ended.",
        [("", int(now))],
    )
    return "\n".join(m) + "\n"


def write_atomic(path, text):
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def main(argv=None):
    ap = argparse.ArgumentParser(prog="sysattr.py")
    ap.add_argument("--duration", type=float, default=1800)
    ap.add_argument("--interval", type=float, default=5)
    ap.add_argument("--label", default="run")
    ap.add_argument("--proc", default="/proc")
    ap.add_argument("--cgroup", default="/sys/fs/cgroup")
    ap.add_argument(
        "--replay", help="read DIR/frame-NNNN/{proc,cgroup} instead of the live system"
    )
    ap.add_argument("--names", help="file of '<container id> <name>' lines")
    ap.add_argument("--json", help="write the JSON report here")
    ap.add_argument("--textfile", help="write pft_sysattr_* metrics here (atomic)")
    ap.add_argument("--top", type=int, default=15)
    ap.add_argument(
        "--exclude-pid",
        type=int,
        action="append",
        default=[],
        help="leave this PID out of the rankings (live runs always exclude their own PID)",
    )
    a = ap.parse_args(argv)
    if a.interval <= 0 or a.duration < a.interval:
        ap.error("need 0 < interval <= duration")
    names = {}
    if a.names:
        for line in read(a.names).splitlines():
            w = line.split()
            if len(w) == 2:
                names[w[0]] = w[1]
    skip = set(a.exclude_pid)
    if not a.replay:
        skip.add(os.getpid())
    acc = Acc(names, skip)
    if a.replay:
        for d in sorted(x for x in os.listdir(a.replay) if x.startswith("frame-")):
            acc.add(
                read_frame(
                    os.path.join(a.replay, d, "proc"),
                    os.path.join(a.replay, d, "cgroup"),
                    names,
                )
            )
        events = None
    else:
        events = ProcEvents(a.proc, names)
        events.start()
        n = int(a.duration // a.interval)
        t0 = time.monotonic()
        for i in range(n + 1):
            acc.add(read_frame(a.proc, a.cgroup, names))
            if i < n:
                time.sleep(max(0.0, t0 + (i + 1) * a.interval - time.monotonic()))
        events.finish()
    st = os.times()
    rep = acc.report(
        a.label,
        a.interval,
        (round(st.user * CLK), round(st.system * CLK)),
        a.top,
        events,
    )
    if a.json:
        write_atomic(a.json, json.dumps(rep, indent=1, sort_keys=True) + "\n")
    if a.textfile:
        write_atomic(a.textfile, metrics(rep, time.time()))
    sys.stdout.write(table(rep))
    return 0


if __name__ == "__main__":
    sys.exit(main())
