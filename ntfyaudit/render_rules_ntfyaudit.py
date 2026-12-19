#!/usr/bin/python3 -I
"""render_rules_ntfyaudit: render the ntfy payload of every loaded alert rule with real label values (read-only).

Usage: render_rules_ntfyaudit.py [--prom URL] [--max-combos N] [--repo DIR] OUT.jsonl

What the Alertmanager -> ntfy bridge would send for an alert is fixed by alerts/ntfy_bridge.py messages():
title "[FIRING] <alertname>", body = the rule's `summary` annotation rendered by Prometheus, priority high for
severity=critical else default. This tool rebuilds that payload for EVERY alerting rule the live Prometheus has
loaded (GET /api/v1/rules), for every real label combination the summary can see:
  1. label sets of the series of every metric the rule's expr names (`count by (<template labels>, host) (...)`),
     so a value that sits in a live series (a host name, a path, a peer address) reaches the template;
  2. label sets the rule's own expr returns right now (labels made by label_replace and the like);
  3. the alerts Prometheus has active now, whose summaries Prometheus rendered itself (no template code of ours).
Every summary is rendered with a small Go-template subset ($labels.X, $value, printf, humanize*, or, if/else
if/else/end with eq, with/else/end, `.`); an action outside that subset is an error, never a silent skip.
$value is a fixed sample (1.5): values are numbers and cannot carry text.

Output: one capture record per rendered payload (format of classify_ntfyaudit.py), sender "alertmanager-bridge",
source "<repo rule file>:<line of the rule's alert: line>", host = the combination's host label (validator if absent).
The file holds RAW rendered text: keep it private (the runner redacts before anything is published).
Exit: 0 written, 2 on any error (Prometheus unreachable, unknown template action, rule file not found in --repo).
"""

import json
import math
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path

SAMPLE_VALUE = 1.5
HTTP_TIMEOUT = 20


class RenderError(Exception):
    pass


# --- Go text/template subset -------------------------------------------------------------------------------
ACTION = re.compile(r"\{\{-?\s*(.*?)\s*-?\}\}", re.S)
STRING = r'"((?:[^"\\]|\\.)*)"'


def parse(tpl):
    """Template text -> nested node list: ("text", s) | ("expr", src) | ("if", [(cond, body)...], else) | ("with",...)"""
    pos, tokens = 0, []
    for m in ACTION.finditer(tpl):
        if m.start() > pos:
            tokens.append(("text", tpl[pos : m.start()]))
        tokens.append(("act", m.group(1)))
        pos = m.end()
    if pos < len(tpl):
        tokens.append(("text", tpl[pos:]))
    nodes, i = _block(tokens, 0, top=True)
    return nodes


def _block(tokens, i, top=False):
    out = []
    while i < len(tokens):
        kind, val = tokens[i]
        if kind == "text":
            out.append(("text", val))
            i += 1
            continue
        if val == "end" or val == "else" or val.startswith("else if "):
            if top:
                raise RenderError(f"unexpected {{{{ {val} }}}}")
            return out, i
        if val.startswith("if ") or val.startswith("with "):
            kw = val.split(" ", 1)[0]
            branches, cond = [], val[len(kw) + 1 :]
            else_body = []
            i += 1
            while True:
                body, i = _block(tokens, i)
                if i >= len(tokens):
                    raise RenderError(f"{{{{ {kw} }}}} without end")
                branches.append((cond, body))
                v = tokens[i][1]
                i += 1
                if v == "end":
                    break
                if v == "else":
                    else_body, i = _block(tokens, i)
                    if i >= len(tokens) or tokens[i][1] != "end":
                        raise RenderError(f"{{{{ {kw} }}}} else without end")
                    i += 1
                    break
                if kw == "with":
                    raise RenderError("else if inside with is not supported")
                cond = v[len("else if ") :]
            out.append((kw, branches, else_body))
            continue
        out.append(("expr", val))
        i += 1
    if not top:
        raise RenderError("block without end")
    return out, i


def _term(src, labels, value, dot):
    src = src.strip()
    m = re.fullmatch(r"\$labels\.([A-Za-z_][A-Za-z0-9_]*)", src)
    if m:
        return labels.get(m.group(1))
    if src == "$value":
        return value
    if src == ".":
        return dot
    m = re.fullmatch(STRING, src)
    if m:
        return bytes(m.group(1), "utf-8").decode("unicode_escape")
    raise RenderError(f"unsupported term: {src}")


def _split_args(src):
    return re.findall(r'"(?:[^"\\]|\\.)*"|\S+', src)


def _call(fn, args, labels, value, dot):
    vals = [_term(a, labels, value, dot) for a in args]
    if fn == "eq":
        return vals[0] == vals[1]
    if fn == "or":
        for v in vals:
            if v:
                return v
        return vals[-1]
    if fn == "printf":
        return go_printf(vals[0], vals[1:])
    if fn in FILTERS:
        return FILTERS[fn](vals[0])
    raise RenderError(f"unsupported function: {fn}")


def evaluate(src, labels, value, dot):
    stages = [s.strip() for s in src.split("|")]
    first = _split_args(stages[0])
    if len(first) == 1:
        cur = _term(first[0], labels, value, dot)
    else:
        cur = _call(first[0], first[1:], labels, value, dot)
    for st in stages[1:]:
        parts = _split_args(st)
        fn, args = parts[0], [_term(a, labels, value, dot) for a in parts[1:]]
        if fn == "printf":
            cur = go_printf(args[0], [*args[1:], cur])
        elif fn in FILTERS and not args:
            cur = FILTERS[fn](cur)
        else:
            raise RenderError(f"unsupported pipeline stage: {st}")
    return cur


def to_text(v):
    if v is None:
        return "<no value>"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, float):
        return f"{v:g}" if not v.is_integer() or abs(v) >= 1e21 else str(int(v))
    return str(v)


def render_nodes(nodes, labels, value, dot=None):
    out = []
    for n in nodes:
        if n[0] == "text":
            out.append(n[1])
        elif n[0] == "expr":
            out.append(to_text(evaluate(n[1], labels, value, dot)))
        else:
            kw, branches, else_body = n
            for cond, body in branches:
                v = evaluate(cond, labels, value, dot)
                if v:
                    out.append(render_nodes(body, labels, value, v if kw == "with" else dot))
                    break
            else:
                out.append(render_nodes(else_body, labels, value, dot))
    return "".join(out)


def render(tpl, labels, value=SAMPLE_VALUE):
    return render_nodes(parse(tpl), labels, value)


def go_printf(fmt, args):
    def conv(m):
        if m.group(0) == "%%":
            return "%"
        if not args:
            raise RenderError(f"printf {fmt!r}: missing argument")
        a = args.pop(0)
        verb, spec = m.group(2), m.group(1)
        if verb in "fFeEg":
            return ("%" + spec + verb) % float(a)
        if verb == "d":
            return ("%" + spec + "d") % int(float(a))
        if verb in "sv":
            return ("%" + spec + "s") % to_text(a)
        if verb == "q":
            return json.dumps(to_text(a))
        raise RenderError(f"printf verb %{verb}")

    args = list(args)
    return re.sub(r"%%|%([-+ 0#]*\d*(?:\.\d+)?)([a-zA-Z])", conv, fmt)


def humanize(v):
    v = float(v)
    if v == 0 or math.isnan(v) or math.isinf(v):
        return f"{v:.4g}"
    for p, s in ((1e24, "Y"), (1e21, "Z"), (1e18, "E"), (1e15, "P"), (1e12, "T"), (1e9, "G"), (1e6, "M"), (1e3, "k")):
        if abs(v) >= p:
            return f"{v / p:.4g}{s}"
    for p, s in ((1e-3, "m"), (1e-6, "u"), (1e-9, "n")):
        if abs(v) >= p:
            return f"{v / p:.4g}{s}" if abs(v) < 1 else f"{v:.4g}"
    return f"{v:.4g}"


def humanize1024(v):
    v = float(v)
    for p, s in ((2**40, "Ti"), (2**30, "Gi"), (2**20, "Mi"), (2**10, "ki")):
        if abs(v) >= p:
            return f"{v / p:.4g}{s}"
    return f"{v:.4g}"


def humanize_duration(v):
    v = float(v)
    if abs(v) < 1:
        return f"{v * 1000:.4g}ms"
    d, r = divmod(int(v), 86400)
    h, r = divmod(r, 3600)
    m, s = divmod(r, 60)
    parts = [f"{d}d"] * bool(d) + [f"{h}h"] * bool(h) + [f"{m}m"] * bool(m) + [f"{s}s"]
    return " ".join(parts)


FILTERS = {
    "humanize": humanize,
    "humanize1024": humanize1024,
    "humanizeDuration": humanize_duration,
    "humanizePercentage": lambda v: f"{float(v) * 100:.4g}%",
}


# --- live Prometheus ---------------------------------------------------------------------------------------
def prom_get(prom, path, **params):
    url = prom.rstrip("/") + path + ("?" + urllib.parse.urlencode(params) if params else "")
    with urllib.request.urlopen(url, timeout=HTTP_TIMEOUT) as r:
        j = json.load(r)
    if j.get("status") != "success":
        raise RenderError(f"prometheus {path}: status {j.get('status')}")
    return j["data"]


def template_labels(tpl):
    return sorted(set(re.findall(r"\$labels\.([A-Za-z_][A-Za-z0-9_]*)", tpl)))


def expr_metrics(expr, known):
    words = set(re.findall(r"[A-Za-z_:][A-Za-z0-9_:]*", re.sub(r'"(?:[^"\\]|\\.)*"', "", expr)))
    return sorted(w for w in words if w in known)


def combos(prom, rule, known, max_combos):
    """Label sets the summary can see: series of the expr's metrics, the expr's current result, active alerts."""
    tpl = rule["annotations"].get("summary", "")
    names = template_labels(tpl)
    by = ", ".join(sorted(set(names) | {"host"}))
    out, seen = [], set()

    def add(lbls, origin):
        merged = dict(lbls)
        merged.update(rule.get("labels", {}))
        merged.setdefault("alertname", rule["name"])
        key = tuple(sorted((k, merged.get(k)) for k in [*names, "host"]))
        if key not in seen and len(out) < max_combos:
            seen.add(key)
            out.append((merged, origin))

    mets = expr_metrics(rule["query"], known)
    if mets:
        sel = '{__name__=~"' + "|".join(re.escape(m) for m in mets) + '"}'
        for r in prom_get(prom, "/api/v1/query", query=f"count by ({by}) ({sel})")["result"]:
            add(r["metric"], "series")
    for r in prom_get(prom, "/api/v1/query", query=f"count by ({by}) ({rule['query']})")["result"]:
        add(r["metric"], "expr")
    if not out:
        add({}, "static")
    return out


def rule_source(repo, rule_file, name):
    rel = Path(rule_file).name
    for cand in (repo / "alerts" / rel, repo / "slo" / rel):
        if cand.is_file():
            for n, ln in enumerate(cand.read_text().splitlines(), 1):
                if re.fullmatch(rf"\s*-\s*alert:\s*{re.escape(name)}\s*", ln):
                    return f"{cand.relative_to(repo).as_posix()}:{n}"
    raise RenderError(f"rule {name} from {rule_file} not found under {repo}/alerts or slo")


def payload(name, severity, summary):
    return {
        "title": f"[FIRING] {name}",
        "message": summary,
        "priority": "high" if severity == "critical" else "default",
        "tags": "rotating_light",
    }


def main(argv):
    prom, max_combos, repo, out = "http://127.0.0.1:9090", 50, Path(__file__).resolve().parent.parent, None
    args = list(argv)
    while args:
        a = args.pop(0)
        if a == "--prom" and args:
            prom = args.pop(0)
        elif a == "--max-combos" and args and args[0].isdigit():
            max_combos = int(args.pop(0))
        elif a == "--repo" and args:
            repo = Path(args.pop(0))
        elif not a.startswith("-") and out is None:
            out = Path(a)
        else:
            print(
                f"usage: render_rules_ntfyaudit.py [--prom URL] [--max-combos N] [--repo DIR] OUT.jsonl ({a})",
                file=sys.stderr,
            )
            return 2
    if out is None:
        print("render_rules_ntfyaudit: OUT.jsonl is required", file=sys.stderr)
        return 2
    recs, rules_n, origins = [], 0, {}
    try:
        known = set(prom_get(prom, "/api/v1/label/__name__/values"))
        groups = prom_get(prom, "/api/v1/rules", type="alert")["groups"]
        for g in groups:
            for rule in g["rules"]:
                rules_n += 1
                src = rule_source(repo, g["file"], rule["name"])
                tpl = rule["annotations"].get("summary", rule["name"])
                for lbls, origin in combos(prom, rule, known, max_combos):
                    origins[origin] = origins.get(origin, 0) + 1
                    host = lbls.get("host") or "validator"
                    summary = render(tpl, lbls)
                    recs.append(
                        {
                            "sender": "alertmanager-bridge",
                            "source": src,
                            "host": host,
                            "origin": origin,
                            "fields": payload(rule["name"], lbls.get("severity"), summary),
                        }
                    )
        for a in prom_get(prom, "/api/v1/alerts")["alerts"]:
            lb = a["labels"]
            src = next((r["source"] for r in recs if r["fields"]["title"] == f"[FIRING] {lb['alertname']}"), "?")
            origins["active"] = origins.get("active", 0) + 1
            recs.append(
                {
                    "sender": "alertmanager-bridge",
                    "source": src,
                    "host": lb.get("host") or "validator",
                    "origin": "active",
                    "fields": payload(lb["alertname"], lb.get("severity"), a["annotations"].get("summary", "")),
                }
            )
    except (RenderError, OSError, ValueError, KeyError) as e:
        print(f"render_rules_ntfyaudit: {type(e).__name__}: {e}", file=sys.stderr)
        return 2
    out.write_text("".join(json.dumps(r, sort_keys=True) + "\n" for r in recs))
    hosts = {}
    for r in recs:
        hosts[r["host"]] = hosts.get(r["host"], 0) + 1
    print(
        f"RESULT: rules={rules_n} payloads={len(recs)} "
        + " ".join(f"origin_{k}={v}" for k, v in sorted(origins.items()))
        + " "
        + " ".join(f"host_{k}={v}" for k, v in sorted(hosts.items()))
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
