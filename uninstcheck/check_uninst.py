#!/usr/bin/env python3
"""uninstcheck: what does each add-on's uninstall remove, disable or leave behind?

Offline, read-only, stdlib only. For every <addon>/install.sh under --root it
  1. extracts the artefacts the installer writes (install/cp/mkdir/ln/touch/tee/`>` targets and calls of
     install-wrapping helper functions, plus useradd) under /usr/local, /etc, /var/lib and /opt, resolving
     simple VAR=literal assignments, ${VAR:-default}, brace lists and for-loops over literal lists;
  2. extracts the uninstall branch(es) (`if $uninstall`, `if [ ... = --uninstall ]`, `uninstall)` case arms, and
     the bodies of functions they call) and their rm/rmdir/userdel and `systemctl disable` actions;
  3. reads the README's "Uninstall" section (a ##..#### heading containing "Uninstall");
and classifies every artefact:
  REMOVED            an rm in the default uninstall covers it (exact path, glob, or rm -r of a parent)
  DISABLED_ONLY      a systemd unit file the uninstall disables (directly or via its .timer/.path) but keeps
  KEPT_DOCUMENTED    not removed by the default uninstall, and the README Uninstall section names it
                     (exact path, glob, brace list or a parent dir written with a trailing "/")
  LEFT_UNDOCUMENTED  not removed and not named                                                       -> open
  UNRESOLVED         write target with a dynamic part; open unless reasons.tsv gives a reason          -> open
  U0                 add-on has no uninstall mode and its README Uninstall section does not say
                     "no uninstall mode"                                                               -> open
rm lines guarded by --purge do not count as the default uninstall; such artefacts carry note "purge removes".
Shared directories that other add-ons/the base install own (e.g. the exporter textfile dir) are not artefacts.
Exit: 0 when open == 0, 1 when anything is open, 2 on usage errors.
"""

from __future__ import annotations

import argparse
import fnmatch
import os
import re
import shlex
import sys
from dataclasses import dataclass, field

PREFIXES = ("/usr/local/", "/etc/", "/var/lib/", "/opt/")
SHARED = {
    "/etc",
    "/etc/systemd/system",
    "/etc/cron.d",
    "/etc/sudoers.d",
    "/etc/apparmor.d",
    "/etc/logrotate.d",
    "/etc/default",
    "/etc/docker",
    "/etc/ssh",
    "/etc/ssh/sshd_config.d",
    "/etc/fail2ban/jail.d",
    "/etc/sysctl.d",
    "/etc/modprobe.d",
    "/etc/audit",
    "/etc/audit/rules.d",
    "/etc/systemd",
    "/etc/systemd/journald.conf.d",
    "/etc/systemd/coredump.conf.d",
    "/usr/local",
    "/usr/local/bin",
    "/usr/local/sbin",
    "/usr/local/lib",
    "/usr/local/share",
    "/var/lib",
    "/var/lib/pft-exporter",
    "/var/lib/pft-exporter/textfile",
    "/opt",
}
UNIT_DIR = "/etc/systemd/system/"
UNIT_SUFFIXES = (".service", ".timer", ".path", ".socket", ".target", ".mount")
CLASSES = (
    "REMOVED",
    "DISABLED_ONLY",
    "RESTORED",
    "KEPT_DOCUMENTED",
    "LEFT_UNDOCUMENTED",
    "UNRESOLVED",
    "U0",
    "EXCLUDED",
    "NA",
)
NO_MODE_PHRASE = "no uninstall mode"
MAX_EXPANSIONS = 16
USER_VARS = {"HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_RUNTIME_DIR", "TMPDIR"}

VAR_RE = re.compile(r"\$\{([A-Za-z_]\w*|[0-9])(?:(:?[-?=+])([^}]*))?\}|\$([A-Za-z_]\w*|[0-9])")
ASSIGN_RE = re.compile(r"^([A-Za-z_]\w*)=(.*)$", re.S)
HEREDOC_RE = re.compile(r"<<-?\s*['\"]?([A-Za-z_]\w*)['\"]?")
FUNC_RE = re.compile(r"^\s*(?:function\s+)?([A-Za-z_][\w-]*)\s*\(\)\s*\{?")
UNINST_IF_RE = re.compile(r"^\s*(?:el)?if\b.*uninstall")
UNINST_ARM_RE = re.compile(r"^\s*(?:\(\s*)?[\"']?(?:--)?uninstall[\"']?\s*\)(.*)$")
APPLY_ARM_RE = re.compile(r"^\s*(?:\(\s*)?[\"']?(?:--)?(?:apply|install)[\"']?\s*\)(.*)$")
UNDO_ARM_RE = re.compile(r"^\s*(?:\(\s*)?[\"']?(?:--)?(?:uninstall|rollback|revert)[\"']?\s*\)(.*)$")
FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})\s*([\w-]*)")
SHELL_FENCES = {"", "bash", "sh", "shell", "console"}
PATH_TOKEN_RE = re.compile(r"/[\w.*{},@+-]+(?:/[\w.*{},@+-]*)*")
ARRAY_RE = re.compile(r"\$\{[A-Za-z_]\w*\[[@*]\]\}")
REDIRECTS = {">", ">>", ">|", "&>", "&>>"}


@dataclass
class Artefact:
    addon: str
    path: str
    kind: str  # file | dir | unit | user | dynamic
    line: int
    cls: str = ""
    by: str = ""  # uninstall line(s)
    note: str = ""
    src: str = "install.sh"  # installer the row comes from, relative to the add-on dir


@dataclass
class Installer:
    addon: str
    rel: str  # path relative to the add-on dir (README.md for the readme kind)
    kind: str  # script | apply | readme


@dataclass
class Removal:
    target: str
    recursive: bool
    purge: bool
    line: int


@dataclass
class Script:
    lines: list[tuple[int, str]]  # (first physical line number, logical line text)
    funcs: dict[str, tuple[int, int]] = field(default_factory=dict)  # name -> (start idx, end idx) in lines


def brace_expand(s: str) -> list[str]:
    m = re.search(r"\{([^{}]*,[^{}]*)\}", s)
    if not m:
        return [s]
    out = []
    for alt in m.group(1).split(","):
        out.extend(brace_expand(s[: m.start()] + alt + s[m.end() :]))
    return out


def strip_cmdsubst(s: str) -> str:
    """s with every $(...) (nesting-aware) replaced by "*"."""
    out, i = [], 0
    while i < len(s):
        if s.startswith("$(", i):
            depth, j = 0, i + 1
            while j < len(s):
                depth += {"(": 1, ")": -1}.get(s[j], 0)
                if depth == 0:
                    break
                j += 1
            out.append("*")
            i = j + 1
            continue
        out.append(s[i])
        i += 1
    return "".join(out)


def strip_comment(line: str) -> str:
    out, q, i = [], "", 0
    while i < len(line):
        c = line[i]
        if q:
            if c == "\\" and q == '"' and i + 1 < len(line):
                out.append(line[i : i + 2])
                i += 2
                continue
            if c == q:
                q = ""
        elif c in "'\"":
            q = c
        elif c == "#" and (i == 0 or line[i - 1] in " \t;"):
            break
        out.append(c)
        i += 1
    return "".join(out)


def unquoted(line: str) -> str:
    """Line with quoted strings blanked: used only for keyword counting."""
    return re.sub(r"'[^']*'|\"(?:\\.|[^\"\\])*\"", '""', line)


def read_script(path: str) -> Script:
    with open(path, encoding="utf-8", errors="replace") as fh:
        raw = fh.read().split("\n")
    return parse_lines(raw, list(range(1, len(raw) + 1)))


def parse_lines(raw: list[str], lnos: list[int]) -> Script:
    """Script from shell lines raw[i] whose physical line numbers are lnos[i]."""
    lines: list[tuple[int, str]] = []
    i, heredoc = 0, None
    while i < len(raw):
        text, start = raw[i], lnos[i]
        if heredoc:
            if text.strip() == heredoc:
                heredoc = None
            i += 1
            continue
        while text.endswith("\\") and i + 1 < len(raw):
            i += 1
            text = text[:-1] + " " + raw[i].strip()
        text = strip_comment(text)
        m = HEREDOC_RE.search(unquoted(text))
        if m:
            heredoc = m.group(1)
        lines.append((start, text))
        i += 1
    sc = Script(lines)
    for idx, (_, text) in enumerate(lines):
        m = FUNC_RE.match(text)
        if m and not text.strip().startswith(("if ", "for ", "while ")):
            end = block_end_braces(lines, idx)
            sc.funcs[m.group(1)] = (idx, end)
    return sc


def block_end_braces(lines: list[tuple[int, str]], idx: int) -> int:
    depth = 0
    for j in range(idx, len(lines)):
        u = unquoted(lines[j][1])
        u = re.sub(r"\$\{[^}]*\}", "", u)
        depth += u.count("{") - u.count("}")
        if depth <= 0 and j >= idx and "{" in unquoted(lines[idx][1]):
            return j
    return len(lines) - 1


def kw_count(text: str, word: str) -> int:
    return len(re.findall(rf"(?:^|[\s;&|(]){word}(?=$|[\s;&|)])", unquoted(text)))


def region_if(lines: list[tuple[int, str]], idx: int) -> tuple[int, int]:
    """[idx, end] of the then-branch of the if starting at lines[idx] (stops at else/elif/fi of depth 1)."""
    depth = 0
    for j in range(idx, len(lines)):
        t = lines[j][1]
        depth += kw_count(t, "if") - kw_count(t, "fi")
        if j == idx:
            if depth <= 0:
                return idx, idx  # one-line if ...; fi
            continue
        if depth == 1 and re.match(r"^\s*(else|elif)\b", t):
            return idx, j - 1
        if depth <= 0:
            return idx, j
    return idx, len(lines) - 1


def region_arm(lines: list[tuple[int, str]], idx: int) -> tuple[int, int]:
    depth = 0
    for j in range(idx, len(lines)):
        t = unquoted(lines[j][1])
        depth += kw_count(t, "case") - kw_count(t, "esac")
        # a one-line `case ... ;; esac` inside the arm does not end it
        t = re.sub(r"(?:^|[\s;&|(])case\b.*?(?:^|[\s;&|)])esac(?=$|[\s;&|)])", " ", t)
        if depth <= 0 and ";;" in t:
            return idx, j
        if depth < 0:
            return idx, j - 1
    return idx, len(lines) - 1


def arm_regions(sc: Script, arm_re: re.Pattern[str], use_if: bool, transitive: bool) -> list[tuple[int, int]]:
    """Line-index ranges of the branches selected by arm_re (and `if ...uninstall` when use_if), plus the bodies
    of functions called there (one level, or all levels when transitive)."""
    regions = []
    for idx, (_, text) in enumerate(sc.lines):
        if use_if and UNINST_IF_RE.match(text):
            regions.append(region_if(sc.lines, idx))
            continue
        m = arm_re.match(text)
        if m:
            rest = m.group(1).strip()
            body = rest[:-2].strip() if rest.endswith(";;") else rest
            if rest.endswith(";;") and all(ASSIGN_RE.match(w) for w in body.rstrip(";").split()):
                continue  # argument parsing: `--uninstall) uninstall=true ;;`
            regions.append(region_arm(sc.lines, idx))
    # functions called from a region are part of it
    seen: set[str] = set()
    todo = list(regions)
    while todo:
        a, b = todo.pop()
        for j in range(a, b + 1):
            for name in sc.funcs:
                if name in seen:
                    continue
                if re.search(rf"(?:^|[\s;&|{{]){re.escape(name)}(?=$|[\s;&|}}])", sc.lines[j][1]):
                    seen.add(name)
                    if transitive:
                        todo.append(sc.funcs[name])
    for name in sorted(seen):
        regions.append(sc.funcs[name])
    return regions


def uninstall_regions(sc: Script) -> list[tuple[int, int]]:
    return arm_regions(sc, UNINST_ARM_RE, use_if=True, transitive=False)


def split_commands(text: str) -> list[list[str]]:
    try:
        lex = shlex.shlex(text, posix=True, punctuation_chars=";&|()<>")
        lex.whitespace_split = True
        lex.commenters = ""
        toks = list(lex)
    except ValueError:
        toks = text.split()
    cmds, cur = [], []
    for t in toks:
        if t in {";", "&&", "||", "|", "&", "(", ")", "()", ";;", "|&", ";;&"}:
            if cur:
                cmds.append(cur)
            cur = []
        else:
            cur.append(t)
    if cur:
        cmds.append(cur)
    out = []
    for c in cmds:
        while c and c[0] in {
            "then",
            "do",
            "else",
            "elif",
            "if",
            "while",
            "until",
            "{",
            "}",
            "!",
            "sudo",
            "command",
            "exec",
            "time",
            "local",
            "export",
            "readonly",
        }:
            c = c[1:]
        while c and c[-1] in {"}", "fi", "done", "esac"}:
            c = c[:-1]
        if c and UNINST_ARM_RE.match(" ".join(c[:2]) if len(c) > 1 and c[1] == ")" else ""):
            c = c[2:]
        if c:
            out.append(c)
    return out


class Env:
    def __init__(self) -> None:
        self.vals: dict[str, set[str]] = {}
        self.dynamic: dict[str, str] = {}
        self.globs: dict[str, set[str]] = {}  # dynamic vars with a literal managed prefix -> "prefix*"
        self.echo: dict[str, str] = {}  # one-line functions that only echo one word: name -> that word
        self.repo: set[str] = set()
        self.arrays: dict[str, set[str]] = {}

    def assign(self, name: str, raw: str) -> None:
        used = set(re.findall(r"\$\{?([A-Za-z_]\w*)", raw))
        if ("dirname" in raw and "pwd" in raw) or "mktemp" in raw or used & (self.repo | USER_VARS):
            self.repo.add(name)  # repo checkout, scratch file or a user's home: never a host artefact
            return
        if re.fullmatch(r"\$\{[A-Za-z_]\w*:?\+.*\}", raw):
            self.vals.setdefault(name, set()).add("")  # ${TEST:+prefix}: empty outside the test suite
            return
        vals = self.subst(raw, self_name=name)
        if vals is None:
            self.dynamic.setdefault(name, "assigned from a command substitution or argument")
            # "$DIR/$(date +%s)" or "$DIR/x-$ts" under a literal managed prefix: every value matches DIR/*
            g = self.subst(self.dynamic_as_glob(strip_cmdsubst(self.expand_echo(raw)), name), self_name=name)
            if g and all(v.startswith(PREFIXES) and v.split("*", 1)[0].count("/") > 2 for v in g):
                self.globs.setdefault(name, set()).update(v.split("*", 1)[0] + "*" for v in g)
            elif g and all(v.startswith("/") and not v.startswith(PREFIXES) for v in g):
                self.repo.add(name)  # e.g. "$BACKUP_DIR/x-$ts" under /var/backups: outside the managed tree
            return
        self.vals.setdefault(name, set()).update(vals)

    def expand_echo(self, s: str) -> str:
        for name, body in self.echo.items():  # $(state_file) with state_file() { echo "$DIR/x.json"; }
            s = s.replace(f"$({name})", body)
        return s

    def dynamic_as_glob(self, s: str, self_name: str) -> str:
        """s with every plain reference to a dynamic, non-glob variable replaced by "*"."""

        def one(m: re.Match[str]) -> str:
            name = m.group(1) or m.group(4)
            if name != self_name and name in self.dynamic and name not in self.globs and not m.group(2):
                return "*"
            return m.group(0)

        return VAR_RE.sub(one, s)

    def subst(self, s: str, self_name: str = "") -> list[str] | None:
        """All literal expansions of s, or None when a part is dynamic."""
        s = self.expand_echo(s)
        if "$(" in s or "`" in s:
            return None
        results = [""]
        pos = 0
        for m in VAR_RE.finditer(s):
            lit = s[pos : m.start()]
            name = m.group(1) or m.group(4)
            op, default = m.group(2), m.group(3)
            if name in self.repo:
                return None
            if name in self.globs and name != self_name and not op:
                options = self.globs[name]
            elif name == self_name or name not in self.vals or name in self.dynamic:
                if op in (":-", "-", ":=", "=") and default is not None:
                    sub = self.subst(default, self_name) if "$" in default else [default]  # ${X:-$R/var/lib/x}
                    if sub is None:
                        return None
                    options = set(sub)
                else:
                    return None
            else:
                options = self.vals[name]
            results = [r + lit + o for r in results for o in sorted(options)][:MAX_EXPANSIONS]
            pos = m.end()
        tail = s[pos:]
        if "$" in tail:
            return None
        return [r + tail for r in results]


ECHO_FUNC_RE = re.compile(
    r"^\s*(?:function\s+)?([A-Za-z_][\w-]*)\s*\(\)\s*\{\s*echo\s+(\"[^\"`]*\"|[^\s;\"'`]+)\s*;\s*\}\s*$"
)


def collect_env(sc: Script) -> Env:
    env = Env()
    for _, text in sc.lines:
        m = ECHO_FUNC_RE.match(text)
        if m and "$(" not in m.group(2):
            env.echo[m.group(1)] = m.group(2).strip('"')
    for _ in range(3):  # fixpoint over a few passes: later lines may define what earlier defaults use
        for _, text in sc.lines:
            m = re.match(r"^\s*for\s+([A-Za-z_]\w*)\s+in\s+(.*?)\s*;\s*do\b", text)
            if m:
                words = []
                try:
                    words = shlex.split(m.group(2))
                except ValueError:
                    words = []
                vals: list[str] = []
                for w in words:
                    am = re.fullmatch(r"\$\{([A-Za-z_]\w*)\[[@*]\]\}", w)
                    if am and am.group(1) in env.arrays:
                        vals.extend(sorted(env.arrays[am.group(1)]))
                        continue
                    x = env.subst(w)
                    if x is None or any(c in w for c in "*?["):
                        env.dynamic[m.group(1)] = "loop over a non-literal list"
                        vals = []
                        break
                    vals.extend(x)
                if vals:
                    env.vals.setdefault(m.group(1), set()).update(vals)
            m = re.match(r"^\s*([A-Za-z_]\w*)\+?=\((.*)\)\s*(?:;.*)?$", text)
            if m:
                try:
                    words = shlex.split(m.group(2))
                except ValueError:
                    words = ["$("]
                if words and all("$" not in w and not w.startswith("-") for w in words):
                    env.arrays.setdefault(m.group(1), set()).update(words)
                continue
            for cmd in split_commands(text):
                if all(ASSIGN_RE.match(w) for w in cmd):
                    for w in cmd:
                        n, v = ASSIGN_RE.match(w).groups()  # type: ignore[union-attr]
                        if v == "" or v in ("true", "false", "0", "1"):
                            continue
                        env.assign(n, v)
    return env


def install_targets(argv: list[str], dir_only: bool = False) -> list[tuple[str, str]]:
    """(target, kind) from an install/cp/ln style argv (argv[0] is the command)."""
    cmd, args = argv[0], [a for a in argv[1:] if not ARRAY_RE.fullmatch(a)]
    with_arg = {"-m", "-o", "-g", "-t", "-S", "--mode", "--owner", "--group", "--target-directory", "--suffix"}
    ops, tdir, mkdir_mode = [], None, cmd == "mkdir" or dir_only
    i = 0
    while i < len(args):
        a = args[i]
        if a in with_arg:
            if a in ("-t", "--target-directory") and i + 1 < len(args):
                tdir = args[i + 1]
            i += 2
            continue
        if a.startswith("--target-directory="):
            tdir = a.split("=", 1)[1]
        elif a.startswith("-") and len(a) > 1 and not a.startswith("--"):
            if cmd == "install" and "d" in a[1:]:
                mkdir_mode = True
        elif not a.startswith("--"):
            ops.append(a)
        i += 1
    if mkdir_mode:
        return [(o, "dir") for o in ops]
    if tdir:
        return [(tdir.rstrip("/") + "/" + os.path.basename(o), "file") for o in ops]
    if len(ops) < 2:
        return []
    dest, srcs = ops[-1], ops[:-1]
    if len(srcs) > 1 or dest.endswith("/"):
        return [(dest.rstrip("/") + "/" + os.path.basename(s), "file") for s in srcs]
    return [(dest, "file")]


def write_targets(cmd: list[str], helpers: dict[str, int]) -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    for k, t in enumerate(cmd[:-1]):
        if t in (">", ">|", "&>"):  # appends (>>, tee -a) edit an existing file; they do not create an artefact
            out.append((cmd[k + 1], "file"))
    words = [w for k, w in enumerate(cmd) if w not in REDIRECTS and (k == 0 or cmd[k - 1] not in REDIRECTS)]
    while words and ASSIGN_RE.match(words[0]):
        words = words[1:]
    if not words:
        return out
    c = words[0]
    if c in ("install", "cp", "ln", "mv"):
        out += install_targets(words)
    elif c == "mkdir":
        out += [(w, "dir") for w in words[1:] if not w.startswith("-") and not re.fullmatch(r"[0-7]{3,4}", w)]
    elif c == "touch" or (c == "tee" and not any(w in ("-a", "--append") for w in words)):
        out += [(w, "file") for w in words[1:] if not w.startswith("-")]
    elif c == "useradd":
        ops = [w for w in words[1:] if not w.startswith("-")]
        if ops:
            out.append(("user:" + ops[-1], "user"))
    elif c == "ssh-keygen" and "-f" in words[:-1]:
        key = words[words.index("-f") + 1]
        out += [(key, "file"), (key + ".pub", "file")]
    elif c in helpers and len(words) > helpers[c]:
        out.append((words[helpers[c]], "file"))
    return out


def find_passthru(sc: Script) -> set[str]:
    """Wrapper functions that execute their arguments as a command (a body line running "$@")."""
    out = set()
    for name, (a, b) in sc.funcs.items():
        for j in range(a, b + 1):  # line a too: one-line `run() { echo "+ $*"; "$@"; }`
            if any(cmd[:1] == ["$@"] for cmd in split_commands(sc.lines[j][1])):
                out.add(name)
    return out


def find_helpers(sc: Script) -> dict[str, int]:
    """Functions whose body installs/copies to a positional argument: name -> index of that argument."""
    helpers = {}
    for name, (a, b) in sc.funcs.items():
        alias: dict[str, int] = {}
        for j in range(a, b + 1):
            for am in re.finditer(r"\b([A-Za-z_]\w*)=\"?\$\{?([1-9])\}?\"?(?=\s|$|;)", sc.lines[j][1]):
                alias[am.group(1)] = int(am.group(2))
            for cmd in split_commands(sc.lines[j][1]):
                if cmd and cmd[0] in ("install", "cp"):
                    tg = install_targets(cmd)
                    for t, _ in tg:
                        m = re.fullmatch(r"\$\{?([1-9])\}?", t)
                        v = re.fullmatch(r"\$\{?([A-Za-z_]\w*)\}?", t)
                        if m:
                            helpers[name] = int(m.group(1))
                        elif v and v.group(1) in alias:
                            helpers[name] = alias[v.group(1)]
    return helpers


def managed(p: str) -> bool:
    return p.startswith(PREFIXES) and p.rstrip("/") not in SHARED


def parse_readme(path: str) -> tuple[str | None, int]:
    """(Uninstall section text or None, its heading line number)."""
    if not os.path.exists(path):
        return None, 0
    with open(path, encoding="utf-8", errors="replace") as fh:
        lines = fh.read().split("\n")
    for i, line in enumerate(lines):
        m = re.match(r"^(#{2,4})\s+.*\buninstall", line, re.I)
        if m:
            level = len(m.group(1))
            body = []
            for nxt in lines[i + 1 :]:
                h = re.match(r"^(#{1,6})\s", nxt)
                if h and len(h.group(1)) <= level:
                    break
                body.append(nxt)
            return "\n".join(body), i + 1
    return None, 0


def documented(art: str, section: str) -> bool:
    if art.startswith("user:"):
        return re.search(rf"\b{re.escape(art[5:])}\b", section) is not None
    for tok in PATH_TOKEN_RE.findall(section):
        tok = tok.rstrip(".,")
        for t in brace_expand(tok):
            if t == art or t.rstrip("/") == art.rstrip("/"):
                return True
            if any(c in t for c in "*?[") and fnmatch.fnmatchcase(art, t):
                return True
            if t.endswith("/") and art.startswith(t):
                return True
    return False


def covered(art: str, rm: Removal) -> bool:
    for t in brace_expand(rm.target):
        t2 = t.rstrip("/")
        if art.rstrip("/") == t2 or (any(c in t for c in "*?[") and fnmatch.fnmatchcase(art, t)):
            return True
        if rm.recursive and art.startswith(t2 + "/"):
            return True
    return False


def load_reasons(path: str | None) -> list[tuple[str, str, str]]:
    rows = []
    if path and os.path.exists(path):
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                if line.strip() and not line.startswith("#"):
                    parts = line.rstrip("\n").split("\t")
                    if len(parts) >= 3 and parts[2].strip():
                        rows.append((parts[0], parts[1], parts[2]))
    return rows


def readme_script(path: str) -> tuple[Script, set[int]]:
    """Shell lines of the README's fenced code blocks (leading `$ ` and `sudo` dropped), and the indexes of those
    inside the Uninstall section (the undo region of a README-installed add-on)."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        md = fh.read().split("\n")
    _, head = parse_readme(path)
    level, end = 0, len(md)
    if head:
        level = len(re.match(r"^(#+)", md[head - 1]).group(1))  # type: ignore[union-attr]
        for k in range(head, len(md)):
            h = re.match(r"^(#{1,6})\s", md[k])
            if h and len(h.group(1)) <= level:
                end = k
                break
    raw, lnos, fence = [], [], None
    for k, line in enumerate(md):
        m = FENCE_RE.match(line)
        if fence is None:
            if m and m.group(2).lower() in SHELL_FENCES:
                fence = m.group(1)[0]
            elif m:
                fence = "x"  # a non-shell block: skip to its end
            continue
        if m and line.strip().startswith(fence * 3 if fence != "x" else ("```", "~~~")):
            fence = None
            continue
        if fence == "x":
            continue
        text = re.sub(r"^\s*\$\s+", "", line)
        text = re.sub(r"(^|[|;&]\s*)sudo\s+(?:-\w+\s+)*", r"\1", text)
        raw.append(text)
        lnos.append(k + 1)
    sc = parse_lines(raw, lnos)
    undo = {i for i, (ln, _) in enumerate(sc.lines) if head and head < ln <= end}
    return sc, undo


def check_addon(
    root: str, addon: str, reasons: list[tuple[str, str, str]], inst: Installer | None = None
) -> list[Artefact]:
    inst = inst or Installer(addon, "install.sh", "script")
    if inst.kind == "readme":
        sc, in_region = readme_script(os.path.join(root, addon, inst.rel))
        regions = [(i, i) for i in sorted(in_region)]
    else:
        sc = read_script(os.path.join(root, addon, inst.rel))
        if inst.kind == "apply":
            regions = arm_regions(sc, UNDO_ARM_RE, use_if=False, transitive=True)
        else:
            regions = uninstall_regions(sc)
        in_region = set()
        for a, b in regions:
            in_region.update(range(a, b + 1))
    env = collect_env(sc)
    helpers = find_helpers(sc)
    in_install: set[int] | None = None  # apply kind: only the apply branch installs
    if inst.kind == "apply":
        in_install = set()
        for a, b in arm_regions(sc, APPLY_ARM_RE, use_if=False, transitive=True):
            in_install.update(range(a, b + 1))
        in_install -= in_region
    helper_bodies = set()
    for name in helpers:
        a, b = sc.funcs[name]
        helper_bodies.update(range(a, b + 1))
    section, _ = parse_readme(os.path.join(root, addon, "README.md"))

    removals: list[Removal] = []
    restored: dict[str, int] = {}
    disabled: dict[str, int] = {}
    moved: set[str] = set()
    arts: dict[str, Artefact] = {}
    passthru = find_passthru(sc)
    for idx, (lno, text) in enumerate(sc.lines):
        purge_line = re.search(r"\bpurge\b", text) is not None
        for cmd in split_commands(text):
            while len(cmd) > 1 and cmd[0] in passthru:
                cmd = cmd[1:]  # `run install ...` with run() { ...; "$@"; }
            if idx in in_region:
                words = [w for w in cmd if not re.fullmatch(r"[0-9]", w)]
                if not words:
                    continue
                head = env.subst(words[0])  # "$SYSTEMCTL" with SYSTEMCTL="${PFT_X_SYSTEMCTL:-systemctl}"
                if head and len(head) == 1:
                    words[0] = os.path.basename(head[0])
                if words[0] in ("rm", "rmdir", "userdel"):
                    rec = words[0] == "rm" and any(w.startswith("-") and "r" in w.lower() for w in words[1:])
                    for w in words[1:]:
                        if w.startswith("-"):
                            continue
                        vals = env.subst(w) or []
                        for v in vals:
                            tgt = "user:" + v if words[0] == "userdel" else v
                            removals.append(Removal(tgt, rec, purge_line, lno))
                elif words[0] in ("cp", "mv", "install") and inst.kind == "apply":
                    for tgt, _ in install_targets(words):  # rollback puts the saved original back
                        for v in env.subst(tgt) or []:
                            restored.setdefault(os.path.normpath(v), lno)
                elif words[0] == "systemctl" and "disable" in words:
                    for w in words[words.index("disable") + 1 :]:
                        vals = env.subst(w)
                        if vals is None:  # template instance "pft-x@$name.timer" disables pft-x@.timer
                            tm = re.fullmatch(r"([\w.-]+@)\$\{?\w+\}?(\.\w+)", w)
                            vals = [tm.group(1) + tm.group(2)] if tm else []
                        for v in vals:
                            if v.endswith(UNIT_SUFFIXES):
                                disabled[v] = lno
                continue
            if idx in helper_bodies or (in_install is not None and idx not in in_install):
                continue
            if cmd[0] == "mv":
                ops = [w for w in cmd[1:] if not w.startswith("-")]
                for src in ops[:-1]:
                    for v in env.subst(src) or []:
                        moved.add(v)
            for tgt, kind in write_targets(cmd, helpers):
                if tgt.startswith("user:"):
                    vals = env.subst(tgt[5:])
                    if vals:
                        for v in vals:
                            arts.setdefault("user:" + v, Artefact(addon, "user:" + v, "user", lno))
                    continue
                if (
                    tgt in ("/dev/null", "/dev/stderr", "/dev/stdout")
                    or tgt.startswith("&")
                    or re.search(r"[\"']", tgt)
                ):
                    continue  # a quote left in a word: a fragment of a quoted script (`docker exec ... sh -c "..."`)
                vals = env.subst(tgt)
                if vals is None:  # "$(state_file)" with a dynamic $CONTAINER: a glob under a managed prefix
                    g = env.subst(env.dynamic_as_glob(strip_cmdsubst(env.expand_echo(tgt)), ""))
                    if g and all(v.startswith(PREFIXES) and v.split("*", 1)[0].count("/") > 2 for v in g):
                        vals = [v.split("*", 1)[0] + "*" for v in g]
                if vals is None:
                    head = tgt.split("$", 1)[0]
                    first = VAR_RE.search(tgt)
                    vname = (first.group(1) or first.group(4)) if first else ""
                    if vname in env.repo or (head and not head.startswith(PREFIXES)) or "$(" in head:
                        continue
                    if not head and vname and vname in env.vals:
                        continue  # a resolved var with a dynamic tail outside the managed tree is handled below
                    key = f"{tgt}"
                    if key not in arts:
                        why = env.dynamic.get(vname, "dynamic part") if vname else "command substitution"
                        arts[key] = Artefact(addon, tgt, "dynamic", lno, note=f"${vname}: {why}" if vname else why)
                    continue
                for v in vals:
                    v = os.path.normpath(v) if v.startswith("/") else v
                    if not managed(v):
                        continue
                    k = "unit" if v.startswith(UNIT_DIR) and v.endswith(UNIT_SUFFIXES) else kind
                    arts.setdefault(v, Artefact(addon, v, k, lno))

    if inst.kind == "readme":  # unit files the add-on ships but no README code block installs
        names = {os.path.basename(a.path) for a in arts.values()}
        for f in sorted(os.listdir(os.path.join(root, addon))):
            if f.endswith(UNIT_SUFFIXES) and f not in names:
                arts[UNIT_DIR + f] = Artefact(addon, UNIT_DIR + f, "unit", 0, note="shipped unit, no install line")
    out = []
    for p in moved:
        arts.pop(p, None)
    for art in arts.values():
        art.src = inst.rel
    for art in sorted(arts.values(), key=lambda a: (a.line, a.path)):
        if art.kind == "dynamic":
            art.cls = "UNRESOLVED"
            for a, pat, why in reasons:
                if a == addon and (pat == art.path or fnmatch.fnmatchcase(art.path, pat)):
                    art.note = f"{art.note}; reason: {why}"
                    break
            else:
                art.note = f"{art.note}; no reason in reasons.tsv"
            out.append(art)
            continue
        default_rm = [r for r in removals if not r.purge and covered(art.path, r)]
        purge_rm = [r for r in removals if r.purge and covered(art.path, r)]
        if default_rm:
            art.cls, art.by = "REMOVED", ",".join(str(r.line) for r in default_rm)
        else:
            unit = os.path.basename(art.path)
            stem = unit.rsplit(".", 1)[0]
            dis = [ln for u, ln in disabled.items() if u == unit or u.rsplit(".", 1)[0] == stem]
            if art.kind == "unit" and dis:
                art.cls, art.by = "DISABLED_ONLY", ",".join(str(x) for x in sorted(set(dis)))
            elif art.path in restored:
                art.cls, art.by = "RESTORED", str(restored[art.path])
            elif section is not None and documented(art.path, section):
                art.cls = "KEPT_DOCUMENTED"
            else:
                art.cls = "LEFT_UNDOCUMENTED"
            if purge_rm:
                art.note = "purge removes (line " + ",".join(str(r.line) for r in purge_rm) + ")"
                if not art.by:
                    art.by = ",".join(str(r.line) for r in purge_rm)
        out.append(art)
    if not regions:
        if section is None or NO_MODE_PHRASE not in section.lower():
            out.insert(
                0,
                Artefact(
                    addon,
                    "-",
                    "addon",
                    0,
                    "U0",
                    note=f"no uninstall mode in {inst.rel}; README "
                    "Uninstall section missing or does not say 'no uninstall mode'",
                    src=inst.rel,
                ),
            )
    return out


def is_open(a: Artefact) -> bool:
    if a.cls in ("LEFT_UNDOCUMENTED", "U0"):
        return True
    return a.cls == "UNRESOLVED" and "reason:" not in a.note


def addons(root: str) -> list[str]:
    """Every top-level directory of the checkout (hidden ones excluded)."""
    return sorted(d for d in os.listdir(root) if not d.startswith(".") and os.path.isdir(os.path.join(root, d)))


def load_exclusions(path: str | None) -> dict[tuple[str, str], str]:
    return {(a, p): why for a, p, why in load_reasons(path)}


def discover(root: str, addon: str) -> list[Installer]:
    """Host installers of one add-on, in this order of rules:
    1. install.sh;  2. install-*.sh;  3. only when 1-2 found nothing: every top-level *.sh with an `apply)` or
    `install)` case arm (undo branch: its `rollback)`/`revert)`/`uninstall)` arm);  4. only when 1-3 found
    nothing: the README, if its shell code blocks install something under the managed prefixes or the add-on
    ships systemd unit files."""
    d = os.path.join(root, addon)
    shs = sorted(f for f in os.listdir(d) if f.endswith(".sh") and os.path.isfile(os.path.join(d, f)))
    found = [Installer(addon, f, "script") for f in shs if f == "install.sh"]
    found += [Installer(addon, f, "script") for f in shs if f.startswith("install-")]
    for f in shs:
        if found or f.startswith("install-"):
            break  # with an installer, an apply mode is the installed tool changing the host at run time
        sc = read_script(os.path.join(d, f))
        if arm_regions(sc, APPLY_ARM_RE, use_if=False, transitive=False):  # not `--apply) apply=1 ;;` parsing
            found.append(Installer(addon, f, "apply"))
    if found or not os.path.isfile(os.path.join(d, "README.md")):
        return found
    inst = Installer(addon, "README.md", "readme")
    if any(r.path != "-" for r in check_addon(root, addon, [], inst)):
        return [inst]
    return []


def check_all(
    root: str, names: list[str], reasons: list[tuple[str, str, str]], excl: dict[tuple[str, str], str]
) -> tuple[list[Artefact], list[Installer]]:
    """All rows of the named add-ons, and the installers checked (exclusions not counted)."""
    rows: list[Artefact] = []
    checked: list[Installer] = []
    for addon in names:
        found = discover(root, addon)
        if not found:
            rows.append(Artefact(addon, "-", "addon", 0, "NA", note="no-host-installer", src="-"))
        for inst in found:
            why = excl.get((addon, inst.rel))
            if why:
                rows.append(Artefact(addon, "-", "addon", 0, "EXCLUDED", note=f"reason: {why}", src=inst.rel))
            else:
                checked.append(inst)
                rows.extend(check_addon(root, addon, reasons, inst))
    return rows, checked


def render_tsv(rows: list[Artefact]) -> str:
    out = ["addon\tinstaller\tclass\topen\tkind\tartefact\tinstall_line\tuninstall_lines\tnote"]
    for a in rows:
        out.append(
            "\t".join(
                [
                    a.addon,
                    a.src,
                    a.cls,
                    "1" if is_open(a) else "0",
                    a.kind,
                    a.path,
                    str(a.line),
                    a.by or "-",
                    a.note or "-",
                ]
            )
        )
    return "\n".join(out) + "\n"


def render_md(rows: list[Artefact], counts: dict[str, int], n_addons: int) -> str:
    out = [
        "# uninstcheck report",
        "",
        f"{n_addons} add-ons, {len(rows)} rows, open={sum(map(is_open, rows))}",
        "",
        "| class | count |",
        "|---|---|",
    ]
    out += [f"| {c} | {counts[c]} |" for c in CLASSES]
    out += [
        "",
        "| add-on | installer | class | artefact | install line | uninstall line(s) | note |",
        "|---|---|---|---|---|---|---|",
    ]
    for a in rows:
        flag = " **(open)**" if is_open(a) else ""
        out.append(
            f"| {a.addon} | {a.src} | {a.cls}{flag} | `{a.path}` | {a.line or '-'} | {a.by or '-'} | {a.note or '-'} |"
        )
    return "\n".join(out) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ap.add_argument(
        "--reasons", default=None, help="TSV addon<TAB>pattern<TAB>reason (default <root>/uninstcheck/reasons.tsv)"
    )
    ap.add_argument(
        "--exclusions",
        default=None,
        help="TSV addon<TAB>installer<TAB>reason (default <root>/uninstcheck/installers.tsv)",
    )
    ap.add_argument("--addon", action="append", default=[], help="only these add-ons")
    ap.add_argument("--tsv", help="write the TSV report here")
    ap.add_argument("--md", help="write the Markdown report here")
    ap.add_argument("--quiet", action="store_true", help="summary only")
    ns = ap.parse_args(argv)
    if not os.path.isdir(ns.root):
        print(f"no such root: {ns.root}", file=sys.stderr)
        return 2
    reasons = load_reasons(ns.reasons or os.path.join(ns.root, "uninstcheck", "reasons.tsv"))
    excl = load_exclusions(ns.exclusions or os.path.join(ns.root, "uninstcheck", "installers.tsv"))
    names = ns.addon or addons(ns.root)
    missing = [a for a in names if not os.path.isdir(os.path.join(ns.root, a))]
    if missing:
        print(f"no such add-on: {', '.join(missing)}", file=sys.stderr)
        return 2
    rows, checked = check_all(ns.root, names, reasons, excl)
    counts = {c: sum(1 for r in rows if r.cls == c) for c in CLASSES}
    n_open = sum(map(is_open, rows))
    if ns.tsv:
        with open(ns.tsv, "w", encoding="utf-8") as fh:
            fh.write(render_tsv(rows))
    if ns.md:
        with open(ns.md, "w", encoding="utf-8") as fh:
            fh.write(render_md(rows, counts, len(names)))
    if not ns.quiet:
        for a in rows:
            if a.cls == "NA":
                print(f"NA no-host-installer {a.addon}")
            elif a.cls == "EXCLUDED":
                print(f"EXCLUDED {a.addon}/{a.src} ({a.note})")
            elif is_open(a):
                why = a.note or "not removed, not named in README Uninstall section"
                print(f"OPEN {a.cls} {a.addon}/{a.src}:{a.line} {a.path} ({why})")
    per_class = " ".join(f"{c}={counts[c]}" for c in CLASSES)
    print(f"SUMMARY addons={len(names)} installers={len(checked)} rows={len(rows)} {per_class} open={n_open}")
    return 1 if n_open else 0


if __name__ == "__main__":
    sys.exit(main())
