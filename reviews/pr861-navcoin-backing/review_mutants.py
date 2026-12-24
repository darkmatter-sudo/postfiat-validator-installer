#!/usr/bin/env python3
"""Mutants and concrete Rust probes for the PR #861 review (market_policy.rs, NAVCoin backing math).

Usage: review_mutants.py <market-policy dir> list
       review_mutants.py <market-policy dir> run ID [ID ...]      (the PR's copies 0-9, this review's M1-M6)
       review_mutants.py <market-policy dir> probe                 (rustc: every mutant's probe + boundary cases)

run: uses the PR's own altered_copies.py machinery (translate the changed Rust with Charon/Aeneas, compile the PR's
proof modules Generated, MulDiv, Backing, Limits against it). For each ID it prints one line
  MUTANT_RESULT <id> <KILLED|SURVIVED|SAME_TRANSLATION|NOT_RUN> by=<theorem> at=<file:line> expected=<theorem>
KILLED = a proof failed (by = the theorem holding the first Lean error); SURVIVED = every proof still compiles;
SAME_TRANSLATION = the changed Rust is outside the translated functions, so nothing can fail (survivor by scope);
NOT_RUN = the copy could not be built (translation or another error; printed above the line). Copy 0 (unedited) must
end SURVIVED. A survivor of the PR's module list is re-checked with Controls.lean added (EXTRA line).

probe: the translated items are cut verbatim out of the unedited and of each changed market_policy.rs, compiled
with rustc (the node's 1.95.0) and run on concrete u128 inputs that reach the changed line, so each mutant's
behaviour change is shown on real Rust, independent of Lean. It also runs the boundary cases s' = s + capacity and
s' = s + capacity + 1 on the unedited file.
"""

import importlib.util
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

SOURCE = "crates/execution/src/market_policy.rs"
# id: (family, what changes, old text (must occur once), new text, expected theorem or None = predicted survivor)
OWN = {
    "M1": (
        "floor/ceiling",
        "mul_div_ceil treats a remainder of 1 as exact (rounds down)",
        "    if product % z == 0 {\n",
        "    if product % z <= 1 {\n",
        "mul_div_ceil_exact",
    ),
    "M2": (
        "capacity bound",
        "the remaining capacity gets one extra usd_e8 before conversion to atoms",
        "verified_net_assets_usd_e8.saturating_sub(backing_required_usd_e8);\n",
        (
            "verified_net_assets_usd_e8\n        .saturating_sub(backing_required_usd_e8)\n"
            "        .checked_add(1)\n        .ok_or(MarketPolicyError::Overflow)?;\n"
        ),
        "capacity_values",
    ),
    "M3": (
        "overflow",
        "an overflowing supply x floor product is read as 0 instead of Overflow",
        (
            "    let rhs = valid_global_supply_after_atoms\n        .checked_mul(nav_floor_usd_e8)\n"
            "        .ok_or(MarketPolicyError::Overflow)?;\n"
        ),
        (
            "    let rhs = match valid_global_supply_after_atoms.checked_mul(nav_floor_usd_e8) {\n"
            "        Some(v) => v,\n        None => 0,\n    };\n"
        ),
        "invariant_exact",
    ),
    "M4": (
        "unit scale",
        "the NAV per unit ignores the unit_scale argument (always 10^18)",
        "        verified_net_assets_usd_e8,\n        unit_scale,\n        valid_global_supply_atoms,\n",
        "        verified_net_assets_usd_e8,\n        DEFAULT_UNIT_SCALE,\n        valid_global_supply_atoms,\n",
        "nav_floor_exact",
    ),
    "M5": (
        "Legacy rounding",
        "Legacy requirement rounds up like VaultSafeV1",
        "            Self::Legacy => mul_div_floor(x, y, z),\n",
        "            Self::Legacy => mul_div_ceil(x, y, z),\n",
        None,
    ),
    "M6": (
        "untranslated wrapper",
        "compute_backing_capacity_with_unit_scale passes Legacy instead of VaultSafeV1",
        "        unit_scale,\n        RequirementRounding::VaultSafeV1,\n    )\n}\n\npub fn compute_backing_capacity_with_rounding(",
        "        unit_scale,\n        RequirementRounding::Legacy,\n    )\n}\n\npub fn compute_backing_capacity_with_rounding(",
        None,
    ),
}
E18 = "1_000_000_000_000_000_000"
SAFE, LEGACY = "RequirementRounding::VaultSafeV1", "RequirementRounding::Legacy"
LIM = "MintCapLimits { policy_max_mint_atoms: 100, venue_bid_depth_atoms: 100, cooldown_mint_atoms: %s }"
# id: Rust expression that reaches the changed line (printed with {:?} for the unedited and the changed file)
PROBE = {
    "1": f"compute_backing_capacity_with_rounding(100_000_000, 999_999_999_999_999_999, 100_000_000, {E18}, {SAFE})",
    "2": "mul_div_ceil(1, 1, 2)",
    "3": f"compute_backing_capacity_with_rounding(1, 0, 3, 1, {SAFE})",
    "4": "post_mint_backing_invariant_holds_with_unit_scale(1, 1, 1, 1)",
    "5": f"compute_backing_capacity_with_rounding(200_000_000, {E18}, 100_000_000, {E18}, {SAFE})",
    "6": f"compute_mint_cap(1_000, 10_000, 1, {LIM % 100})",
    "7": f"compute_mint_cap(1_000, 10_000, 100, {LIM % 1})",
    "8": "compute_nav_floor_with_unit_scale(1, 1, 5_000, 1)",
    "9": "check_bps(10_000)",
    "M1": "mul_div_ceil(1, 1, 2)",
    "M2": f"compute_backing_capacity_with_rounding(200_000_000, {E18}, 100_000_000, {E18}, {SAFE})",
    "M3": "post_mint_backing_invariant_holds_with_unit_scale(1, u128::MAX, 2, 1)",
    "M4": "compute_nav_floor_with_unit_scale(100, 10, 10_000, 1)",
    "M5": f"compute_backing_capacity_with_rounding(100_000_000, 999_999_999_999_999_999, 100_000_000, {E18}, {LEGACY})",
    "M6": f"compute_backing_capacity_with_unit_scale(100_000_000, 999_999_999_999_999_999, 100_000_000, {E18})",
}
# items cut out of market_policy.rs for the probe (first line of each item; it ends at the next "}" in column 0)
ITEMS = [
    "pub enum MarketPolicyError {",
    "pub struct NavFloor {",
    "pub struct BackingCapacity {",
    "pub struct MintCapLimits {",
    "pub struct MintCap {",
    "pub enum RequirementRounding {",
    "impl RequirementRounding {",
    "pub fn mul_div_floor(",
    "pub fn mul_div_ceil(",
    "pub fn compute_nav_floor_with_unit_scale(",
    "pub fn compute_backing_capacity_with_unit_scale(",
    "pub fn compute_backing_capacity_with_rounding(",
    "pub fn post_mint_backing_invariant_holds(",
    "pub fn post_mint_backing_invariant_holds_with_unit_scale(",
    "pub fn compute_mint_cap(",
    "fn check_bps(",
]
CONSTS = [
    "pub const BPS: u128 = 10_000;",
    "pub const DEFAULT_UNIT_SCALE: u128 = 1_000_000_000_000_000_000;",
]
BOUNDARY = r"""
fn boundary() {
    let safe = RequirementRounding::VaultSafeV1;
    let wide = MintCapLimits { policy_max_mint_atoms: u128::MAX, venue_bid_depth_atoms: u128::MAX, cooldown_mint_atoms: u128::MAX };
    // B1 divisible (no rounding), B2 rounding, B3 under-backed (capacity 0), B4 assets x scale overflows u128
    let cases: [(&str, u128, u128, u128, u128); 4] = [
        ("B1", 150_000_000_000_000, 1_000_000 * DEFAULT_UNIT_SCALE, 100_000_000, DEFAULT_UNIT_SCALE),
        ("B2", 987_654_321_098_765, 123_456_789_012_345_678_901_234, 95_000_001, DEFAULT_UNIT_SCALE),
        ("B3", 1, DEFAULT_UNIT_SCALE, 100_000_000, DEFAULT_UNIT_SCALE),
        ("B4", u128::MAX / DEFAULT_UNIT_SCALE + 1, 10_000_000_000, 100_000_000, DEFAULT_UNIT_SCALE),
    ];
    for (name, a, s, f, u) in cases {
        let c = compute_backing_capacity_with_rounding(a, s, f, u, safe).unwrap();
        let cap = c.verified_capacity_remaining_atoms;
        let at = post_mint_backing_invariant_holds_with_unit_scale(a, s + cap, f, u);
        let over = post_mint_backing_invariant_holds_with_unit_scale(a, s + cap + 1, f, u);
        let now = post_mint_backing_invariant_holds_with_unit_scale(a, s, f, u);
        let wrap = post_mint_backing_invariant_holds(a, s + cap, f);
        let exact = a.checked_mul(u).map(|p| p / f);
        let slack = exact.map(|m| m.saturating_sub(s + cap));
        let m = compute_mint_cap(s, 10_000, cap, wide).unwrap();
        let m_at = post_mint_backing_invariant_holds_with_unit_scale(a, s + m.mint_cap_atoms, f, u);
        let m_over = post_mint_backing_invariant_holds_with_unit_scale(a, s + m.mint_cap_atoms + 1, f, u);
        println!("BOUNDARY {name} a={a} s={s} f={f} u={u} required_usd_e8={} capacity_atoms={cap}", c.backing_required_usd_e8);
        println!("BOUNDARY {name} invariant(s)={now:?} invariant(s+capacity)={at:?} invariant(s+capacity+1)={over:?} default_scale_wrapper(s+capacity)={wrap:?}");
        println!("BOUNDARY {name} exact_max_supply={exact:?} slack_atoms={slack:?} u/f+1={}", u / f + 1);
        println!("BOUNDARY {name} mint_cap={} invariant(s+mint_cap)={m_at:?} invariant(s+mint_cap+1)={m_over:?}", m.mint_cap_atoms);
    }
}
"""


def load(here):
    spec = importlib.util.spec_from_file_location(
        "altered_copies", here / "altered_copies.py"
    )
    ac = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ac)
    return ac


def specs(ac):
    """id -> (what, old, new, expected) for the PR's copies and this review's mutants."""
    out = {k: (what, old, new, exp) for k, (what, old, new, exp) in ac.COPIES.items()}
    for k, (fam, what, old, new, exp) in OWN.items():
        out[k] = (f"[{fam}] {what}", old, new, exp)
    return out


def do_list(ac):
    for k, (what, old, new, exp) in specs(ac).items():
        origin = "review" if k in OWN else "PR copy"
        print(f"{k}\t{origin}\t{what}\texpect {exp or 'survives (predicted)'}")
        if old:
            print(f"{k}\t-\t{old!r}")
            print(f"{k}\t+\t{new!r}")
        print(f"{k}\tprobe\t{PROBE.get(k, '-')}")


def do_run(here, ac, keys):
    table = specs(ac)
    for k in keys:
        if k not in table:
            sys.exit(f"unknown mutant {k}")
    for k in OWN:
        what, old, new, exp = table[k]
        ac.COPIES[k] = (what, old, new, exp)
    first = {}
    orig_lean = ac.subprocess.run

    def run(cmd, *a, **kw):
        p = orig_lean(cmd, *a, **kw)
        if isinstance(cmd, list) and cmd[:2] == ["lean", "-o"] and p.returncode:
            err = next(
                (
                    ln
                    for ln in p.stdout.splitlines()
                    if re.search(r"\.lean:\d+:\d+: error", ln)
                ),
                "",
            )
            first.setdefault("lean", err)
            print(f"LEAN {cmd[-1]}: {err[:300]}", flush=True)
        return p

    ac.subprocess.run = run
    orig_theorem_at = ac.theorem_at

    def theorem_at(path, line):
        name = orig_theorem_at(path, line)
        first["at"] = f"MarketPolicy/{path.name}:{line}"
        first["src"] = path.read_text().splitlines()[line - 1].strip()[:100]
        return name

    ac.theorem_at = theorem_at
    root = Path(
        subprocess.run(
            ["git", "-C", here, "rev-parse", "--show-toplevel"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
    )
    modules = list(ac.MODULES)
    fails = 0
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        subprocess.run(
            [
                "git",
                "-C",
                root,
                "worktree",
                "add",
                "--quiet",
                "--detach",
                tmp / "tree",
                "HEAD",
            ],
            check=True,
        )
        try:
            deps = ac.lean_path()
            for k in keys:
                what, old, new, exp = table[k]
                print(f"## mutant {k}: {what}", flush=True)
                if old:
                    print("\n".join(f"  - {ln}" for ln in old.splitlines()))
                    print("\n".join(f"  + {ln}" for ln in new.splitlines()))
                status, by, at = run_one(ac, k, deps, tmp, first, modules)
                print(
                    f"MUTANT_RESULT {k} {status} by={by} at={at} expected={exp or 'none'}",
                    flush=True,
                )
                if status == "SURVIVED" and k != "0":
                    ac.MODULES = modules + ["Controls"]
                    s2, by2, at2 = run_one(
                        ac, f"{k}x", deps, tmp, first, modules + ["Controls"], key=k
                    )
                    ac.MODULES = modules
                    print(
                        f"EXTRA {k} with Controls.lean added: {s2} by={by2} at={at2}",
                        flush=True,
                    )
                want = (
                    "SURVIVED"
                    if k == "0"
                    else "KILLED"
                    if exp
                    else ("SURVIVED", "SAME_TRANSLATION")
                )
                ok = status in want if isinstance(want, tuple) else status == want
                if ok and status == "KILLED":
                    ok = by == exp
                print(
                    f"{'PASS' if ok else 'FAIL'}  {k}: {status} (expected {exp or 'a survivor'})",
                    flush=True,
                )
                fails += not ok
        finally:
            subprocess.run(
                ["git", "-C", root, "worktree", "remove", "--force", tmp / "tree"],
                check=True,
            )
    return fails


def run_one(ac, k, deps, tmp, first, modules, key=None):
    """Run altered_copies.run for one key; map its result and its sys.exit messages to a status."""
    first.clear()
    key = key or k
    sub = tmp / f"run-{k}"
    sub.mkdir()
    out = []
    orig_print = print

    def capture(*a, **kw):
        out.append(" ".join(str(x) for x in a))
        orig_print(*a, **kw)

    ac.print = capture
    try:
        ac.run(key, deps, tmp / "tree", sub)
    except SystemExit as e:
        msg = str(e.code)
        print(msg, flush=True)
        if "translation did not change" in msg:
            return "SAME_TRANSLATION", "-", "-"
        return "NOT_RUN", "-", "-"
    except subprocess.CalledProcessError as e:
        print(f"translation failed: {e}", flush=True)
        return "NOT_RUN", "-", "-"
    finally:
        ac.print = orig_print
    line = out[-1] if out else ""
    m = re.search(r"proof fails at (\w+)", line)
    if m:
        print(
            f"KILL {first.get('at', '?')} in {m.group(1)}: {first.get('src', '')}",
            flush=True,
        )
        return "KILLED", m.group(1), first.get("at", "?")
    if "all proofs pass" in line:
        return "SURVIVED", "-", "-"
    return "NOT_RUN", "-", "-"


def extract(text):
    lines = text.splitlines()
    parts = ["#![allow(dead_code, unused_imports)]", *CONSTS]
    for c in CONSTS:
        if text.count(c) != 1:
            sys.exit(f"probe: const line occurs {text.count(c)} times: {c}")
    for head in ITEMS:
        starts = [i for i, ln in enumerate(lines) if ln.startswith(head)]
        if len(starts) != 1:
            sys.exit(f"probe: item start occurs {len(starts)} times: {head}")
        i = starts[0]
        while i > 0 and lines[i - 1].startswith("#["):
            i -= 1
        j = starts[0]
        while lines[j] != "}":
            j += 1
        parts.append("\n".join(lines[i : j + 1]))
    return "\n\n".join(parts) + "\n"


def program(text):
    calls = "\n".join(
        f'    println!("PROBE {k} {{:?}}", {e});' for k, e in PROBE.items()
    )
    return (
        extract(text)
        + BOUNDARY
        + '\nfn main() {\n    if std::env::args().nth(1).as_deref() == Some("boundary") {\n'
        "        boundary();\n        return;\n    }\n" + calls + "\n}\n"
    )


def build_and_run(src, tmp, name, *args):
    rs, exe = tmp / f"{name}.rs", tmp / name
    rs.write_text(src)
    # cwd outside the repo: its rust-toolchain.toml must not make rustup switch toolchains
    p = subprocess.run(
        ["rustc", "--edition", "2021", "-O", "-o", exe, rs],
        check=False,
        cwd=tmp,
        capture_output=True,
        text=True,
    )
    if p.returncode:
        print(p.stderr)
        sys.exit(f"probe: rustc failed for {name}")
    p = subprocess.run([exe, *args], check=False, capture_output=True, text=True)
    if p.returncode:
        print(p.stdout + p.stderr)
        sys.exit(f"probe: {name} {' '.join(args)} exited {p.returncode}")
    return p.stdout.splitlines()


def do_probe(here, ac):
    root = Path(
        subprocess.run(
            ["git", "-C", here, "rev-parse", "--show-toplevel"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
    )
    base = (root / SOURCE).read_text()
    print(
        subprocess.run(
            ["rustc", "--version"], check=False, cwd="/", capture_output=True, text=True
        ).stdout.strip(),
        flush=True,
    )
    table = specs(ac)
    fails = 0
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        src = program(base)
        print(
            f"probe source: {len(src.splitlines())} lines, items cut verbatim from {SOURCE}",
            flush=True,
        )
        ref = build_and_run(src, tmp, "base")
        got = dict(ln.split(" ", 2)[1:] for ln in ref if ln.startswith("PROBE "))
        for k, expr in PROBE.items():
            _what, old, new, _exp = table[k]
            if base.count(old) != 1:
                sys.exit(
                    f"probe {k}: the text to change occurs {base.count(old)} times, expected 1"
                )
            out = build_and_run(program(base.replace(old, new)), tmp, f"m{k}")
            mut = dict(ln.split(" ", 2)[1:] for ln in out if ln.startswith("PROBE "))[k]
            differs = mut != got[k]
            print(
                f"MUTANT_PROBE {k} {expr} -> unedited={got[k]} changed={mut} differs={'yes' if differs else 'no'}",
                flush=True,
            )
            fails += not differs
        for ln in build_and_run(src, tmp, "base", "boundary"):
            print(ln)
    print(f"PROBE_RESULT fails={fails}")
    return fails


def main():
    if len(sys.argv) < 3 or sys.argv[2] not in ("list", "run", "probe"):
        sys.exit(__doc__)
    here = Path(sys.argv[1]).resolve()
    os.chdir(here)
    ac = load(here)
    if sys.argv[2] == "list":
        do_list(ac)
    elif sys.argv[2] == "run":
        sys.exit(
            1 if do_run(here, ac, sys.argv[3:] or sys.exit("run needs IDs")) else 0
        )
    else:
        sys.exit(1 if do_probe(here, ac) else 0)


if __name__ == "__main__":
    main()
