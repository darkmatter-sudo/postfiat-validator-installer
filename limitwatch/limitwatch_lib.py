#!/usr/bin/env python3
"""limitwatch: read-only per-rule counters of the TCP 2559 peer-port rate limits, as a Prometheus textfile.

Input: `iptables-save -c -t filter` / `ip6tables-save -c -t filter` output (one file per family). Each rate-limit
rule is found by its SHAPE (chain, match options, target), never by position or rule number, so a rule inserted
above it or a re-ordered chain does not shift the counters onto the wrong label. Labels are a fixed vocabulary
(host, family, layer, rule): no address, interface or comment text from the ruleset ever reaches the output.

Layers and rules (see README.md "Rule shapes"):
  docker_user  chain DOCKER-USER, the FORWARD path of a Docker-published 2559 (expected when the family has a
               DOCKER-chain ACCEPT for --dport 2559):
                 established     --state/--ctstate RELATED,ESTABLISHED -j ACCEPT
                 connlimit_drop  --connlimit-above N -j DROP|REJECT          (drops: per-source connection cap)
                 new_accept      state NEW -m limit -j ACCEPT
                 new_drop        state NEW -j DROP|REJECT, no limit match    (drops: NEW over the rate)
  ufw          chain ufw-user-input / ufw6-user-input, the INPUT path (`ufw limit 2559/tcp`; expected when that
               chain has any rule for port 2559, so a plain `ufw allow 2559` without the limit is a missing limit,
               while a family where UFW does not open 2559 at all, default deny, is not expected):
                 recent_set      -m recent --set
                 recent_limit    -m recent --update ... -j ufw[6]-user-limit (drops: the limit chain REJECTs)
                 limit_accept    -j ufw[6]-user-limit-accept

Subcommands (python3 -I limitwatch_lib.py ...):
  render HOST V4FILE V6FILE STATEFILE NOW   print the textfile to stdout, update STATEFILE (reset tracking);
                                            exit 0 every expected rule present once and in order, 1 otherwise
                                            (the textfile still says which), 2 input/usage error
  status V4FILE V6FILE                      human table, same exit codes
A family file that is "-" or missing means that family could not be read: pft_limitwatch_up{family} 0, no rules.
"""

import json
import os
import re
import shlex
import sys

PORT = "2559"
MAX_BYTES = 65536
LABEL_RE = re.compile(r"^[a-z][a-z0-9_-]{0,31}$")
COUNTER_RE = re.compile(r"^\[(\d+):(\d+)\] (-A .*)$")

LAYERS = {
    "docker_user": ["established", "connlimit_drop", "new_accept", "new_drop"],
    "ufw": ["recent_set", "recent_limit", "limit_accept"],
}
DROP_RULES = {("docker_user", "connlimit_drop"), ("docker_user", "new_drop"), ("ufw", "recent_limit")}
FAMILIES = ["v4", "v6"]


def opts(tokens):
    """Option -> list of values (flags without a value map to ""), plus the set of negated options."""
    out, neg, i = {}, set(), 0
    while i < len(tokens):
        t = tokens[i]
        if t == "!":
            neg.add(tokens[i + 1] if i + 1 < len(tokens) else "")
            i += 1
            continue
        if t.startswith("-"):
            vals = []
            while i + 1 < len(tokens) and not tokens[i + 1].startswith("-") and tokens[i + 1] != "!":
                vals.append(tokens[i + 1])
                i += 1
            out.setdefault(t, []).append(" ".join(vals))
        i += 1
    return out, neg


def ufw_chain(family):
    return "ufw-user-input" if family == "v4" else "ufw6-user-input"


def ufw_prefix(family):
    return "ufw-user" if family == "v4" else "ufw6-user"


def classify(family, chain, o, neg):
    """(layer, rule) for one 2559 rule, or None. Only exact shapes count; a negated port/state never matches."""
    if o.get("--dport") != [PORT] or "--dport" in neg or o.get("-p") != ["tcp"]:
        return None
    if "--state" in neg or "--ctstate" in neg:
        return None
    target = (o.get("-j") or [""])[0].split(" ")[0]
    states = set()
    for key in ("--state", "--ctstate"):
        for v in o.get(key, []):
            states.update(v.split(","))
    has_limit = "--limit" in o
    if chain == "DOCKER-USER":
        if "--connlimit-above" in o:
            return ("docker_user", "connlimit_drop") if target in ("DROP", "REJECT") else None
        if states == {"RELATED", "ESTABLISHED"} and target == "ACCEPT":
            return "docker_user", "established"
        if states == {"NEW"} and has_limit and target == "ACCEPT":
            return "docker_user", "new_accept"
        if states == {"NEW"} and not has_limit and target in ("DROP", "REJECT"):
            return "docker_user", "new_drop"
        return None
    if chain == ufw_chain(family):
        p = ufw_prefix(family)
        if "--set" in o and target == "":
            return "ufw", "recent_set"
        if "--update" in o and target == f"{p}-limit":
            return "ufw", "recent_limit"
        if target == f"{p}-limit-accept" and "--set" not in o and "--update" not in o:
            return "ufw", "limit_accept"
    return None


def parse(text, family):
    """-> dict: chains (set), docker_2559 / ufw_2559 (bool), matches {(layer, rule): [(pos, pkts, bytes)]}, bad (int)."""
    res = {"chains": set(), "docker_2559": False, "ufw_2559": False, "matches": {}, "bad": 0}
    in_filter = False
    for pos, line in enumerate(text.splitlines()):
        if line.startswith("*"):
            in_filter = line == "*filter"
            continue
        if not in_filter:
            continue
        if line.startswith(":"):
            res["chains"].add(line[1:].split(" ")[0])
            continue
        m = COUNTER_RE.match(line)
        if not m:
            if line.startswith(("-A", "[")):
                res["bad"] += 1  # a rule line without [pkts:bytes]: not `-save -c` output
            continue
        try:
            tokens = shlex.split(m.group(3))
        except ValueError:
            res["bad"] += 1
            continue
        chain = tokens[1]
        o, neg = opts(tokens[2:])
        if (
            chain == "DOCKER"
            and o.get("--dport") == [PORT]
            and o.get("-p") == ["tcp"]
            and (o.get("-j") or [""])[0] == "ACCEPT"
        ):
            res["docker_2559"] = True
            continue
        if chain == ufw_chain(family) and (
            o.get("--dport") == [PORT] or PORT in ",".join(o.get("--dports", [])).split(",")
        ):
            res["ufw_2559"] = True
        c = classify(family, chain, o, neg)
        if c:
            res["matches"].setdefault(c, []).append((pos, int(m.group(1)), int(m.group(2))))
    return res


def expected(family, p):
    return {"docker_user": p["docker_2559"], "ufw": p["ufw_2559"]}


def layer_ok(layer, p):
    """Every rule of the layer matched exactly once, and in the declared order."""
    pos = []
    for r in LAYERS[layer]:
        ms = p["matches"].get((layer, r), [])
        if len(ms) != 1:
            return False
        pos.append(ms[0][0])
    return pos == sorted(pos)


def read_family(path, family):
    if path == "-" or not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    p = parse(text, family)
    if "*filter" not in text.splitlines() or p["bad"]:
        return None
    return p


def load_state(path):
    try:
        with open(path, encoding="utf-8") as f:
            s = json.load(f)
        return s if isinstance(s, dict) and isinstance(s.get("rules"), dict) else {"rules": {}}
    except (OSError, ValueError):
        return {"rules": {}}


def save_state(path, s):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(s, f, sort_keys=True)
    os.replace(tmp, path)


def render(host, fams, state, now):
    """-> (text, rc, new_state). fams: {family: parsed or None}."""
    L = f'host="{host}"'
    out, problems = [], 0
    rules = state.get("rules", {})
    new_rules = {}

    def head(name, typ, help_):
        out.append(f"# HELP pft_limitwatch_{name} {help_}")
        out.append(f"# TYPE pft_limitwatch_{name} {typ}")

    head("up", "gauge", "1 = this family's filter table was read and parsed.")
    for fam in FAMILIES:
        out.append(f'pft_limitwatch_up{{{L},family="{fam}"}} {0 if fams.get(fam) is None else 1}')
    head("last_run_timestamp_seconds", "gauge", "Unix time of the last collector run.")
    out.append(f"pft_limitwatch_last_run_timestamp_seconds{{{L}}} {now}")
    head("layer_expected", "gauge", "1 = this layer must carry the 2559 limit on this family (see README).")
    exp_lines, ok_lines, match_lines, pkt_lines, byte_lines, reset_lines = [], [], [], [], [], []
    for fam in FAMILIES:
        p = fams.get(fam)
        if p is None:
            continue
        exp = expected(fam, p)
        for layer, rnames in LAYERS.items():
            fl = f'{L},family="{fam}",layer="{layer}"'
            exp_lines.append(f"pft_limitwatch_layer_expected{{{fl}}} {int(exp[layer])}")
            ok = layer_ok(layer, p)
            ok_lines.append(f"pft_limitwatch_layer_ok{{{fl}}} {int(ok)}")
            if exp[layer] and not ok:
                problems += 1
            for r in rnames:
                ms = p["matches"].get((layer, r), [])
                rl = f'{fl},rule="{r}",action="{"drop" if (layer, r) in DROP_RULES else "accept"}"'
                match_lines.append(f"pft_limitwatch_rule_matches{{{rl}}} {len(ms)}")
                key = f"{fam}/{layer}/{r}"
                prev = rules.get(key, {})
                resets = int(prev.get("resets", 0))
                if not ms:
                    if prev:
                        new_rules[key] = {"pkts": 0, "bytes": 0, "resets": resets}
                    reset_lines.append(f"pft_limitwatch_counter_resets_total{{{rl}}} {resets}")
                    continue
                pk = sum(m[1] for m in ms)
                by = sum(m[2] for m in ms)
                # an absent rule is stored with 0/0, so a re-added rule counting up from 0 is not a reset
                if prev and (pk < int(prev.get("pkts", 0)) or by < int(prev.get("bytes", 0))):
                    resets += 1
                new_rules[key] = {"pkts": pk, "bytes": by, "resets": resets}
                pkt_lines.append(f"pft_limitwatch_rule_packets_total{{{rl}}} {pk}")
                byte_lines.append(f"pft_limitwatch_rule_bytes_total{{{rl}}} {by}")
                reset_lines.append(f"pft_limitwatch_counter_resets_total{{{rl}}} {resets}")
    out.extend(exp_lines)
    head("layer_ok", "gauge", "1 = every rule of the layer matched exactly once and in order.")
    out.extend(ok_lines)
    head("rule_matches", "gauge", "Rules matching this shape (1 = present, 0 = absent, >1 = duplicate).")
    out.extend(match_lines)
    head("rule_packets_total", "counter", "Packets counted by the rule(s) of this shape (absent rule = no sample).")
    out.extend(pkt_lines)
    head("rule_bytes_total", "counter", "Bytes counted by the rule(s) of this shape (absent rule = no sample).")
    out.extend(byte_lines)
    head("counter_resets_total", "counter", "Collector runs that saw this rule's counters go down (flush/reload).")
    out.extend(reset_lines)
    if any(fams.get(f) is None for f in FAMILIES):
        problems += 1
    text = "\n".join(out) + "\n"
    return text, (0 if problems == 0 else 1), {"rules": new_rules}


def main(argv):
    if len(argv) >= 1 and argv[0] == "render" and len(argv) == 6:
        host, v4, v6, statefile, now = argv[1:]
        if not LABEL_RE.match(host) or not now.isdigit():
            print("limitwatch: bad HOST or NOW", file=sys.stderr)
            return 2
        fams = {"v4": read_family(v4, "v4"), "v6": read_family(v6, "v6")}
        text, rc, st = render(host, fams, load_state(statefile), int(now))
        if len(text.encode()) > MAX_BYTES:
            print(f"limitwatch: output {len(text.encode())} bytes > {MAX_BYTES}", file=sys.stderr)
            return 2
        sys.stdout.write(text)
        save_state(statefile, st)
        return rc
    if len(argv) == 3 and argv[0] == "status":
        rc = 0
        for fam, path in (("v4", argv[1]), ("v6", argv[2])):
            p = read_family(path, fam)
            if p is None:
                print(f"{fam:3} UNREADABLE")
                rc = 1
                continue
            exp = expected(fam, p)
            for layer, rnames in LAYERS.items():
                ok = layer_ok(layer, p)
                verdict = "OK" if ok else ("MISSING/DUPLICATE/ORDER" if exp[layer] else "n/a")
                if exp[layer] and not ok:
                    rc = 1
                print(f"{fam:3} {layer:12} expected={int(exp[layer])} {verdict}")
                for r in rnames:
                    ms = p["matches"].get((layer, r), [])
                    pk = sum(m[1] for m in ms)
                    print(f"      {r:15} matches={len(ms)} packets={pk}")
        return rc
    print(__doc__.split("Subcommands")[1], file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
