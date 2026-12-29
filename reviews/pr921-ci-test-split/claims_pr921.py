#!/usr/bin/env python3
"""Reconcile the numeric claims of postfiatorg/postfiatl1v2 PR #921 from cargo test listings.

Run from the root of a postfiatl1v2 checkout at the PR head (cargo on PATH, offline is fine). It loads that
checkout's scripts/check-rust-ci-test-split as a module, so test ownership, command parsing and filter
matching are exactly the PR's own.

  claims_pr921.py --ws L --root L --others L --ws-ignored L --root-ignored L --others-ignored L
                  --others-build "<cargo args>" --root-build "<cargo args>" --base-workflow BASE.yml
                  --others-noroot L --pr-body PR921-BODY.md [--extra-workflow W ...] --workflow .github/workflows/rust-ci.yml

L files are `cargo test <build> -- --list` outputs; the *-ignored ones add `--ignored` (ignored tests only).
Prints one "CLAIM <name> <value>" line per number, the lists behind them, and nothing else on stdout.
"""

import argparse
import importlib.machinery
import importlib.util
import re
import shlex
import sys
from collections import Counter
from pathlib import Path

import yaml  # PyYAML, as the PR's check


def load_check():
    loader = importlib.machinery.SourceFileLoader(
        "split_check", "scripts/check-rust-ci-test-split"
    )
    spec = importlib.util.spec_from_loader("split_check", loader)
    module = importlib.util.module_from_spec(spec)
    sys.modules["split_check"] = module
    loader.exec_module(module)
    return module


def owned(check, listing, targets):
    """{(package, binary, test)} for a listing; binary = (source path, crate)."""
    out = set()
    for binary, tests in check.read_listing(listing).items():
        found = targets.get(binary, [])
        if len(found) != 1:
            sys.exit(
                f"{listing}: binary {binary} matches {len(found)} workspace targets"
            )
        out.update((found[0][0], binary, test) for test in tests)
    return out


VALUE_OPTIONS = ("-p", "--package", "--exclude", "--features", "--bin", "--test")


def run_nowhere(check, listing, build, workflow, members, targets):
    """{(binary, test)} that no command of `workflow` runs in `build`.

    Same counting as main() of the PR's check (owner, feature comparison, selects), with the workflow as a
    parameter and the full set returned (main() prints only the first 50). --ignored and --manifest-path
    commands are outside the split there and here."""
    binaries = check.read_listing(listing)
    build_args, _, _ = check.packages_and_targets(shlex.split(build), members)
    owner = {b: targets[b][0] for b in binaries}
    listed = {p for p, _ in owner.values()}
    listed_features = check.member_features(build_args, members)
    ran = set()
    for job, tokens in check.cargo_test_commands(workflow):
        cargo_args, filters, skips, exact, ignored = check.selection(tokens)
        if ignored or "--manifest-path" in cargo_args:
            continue
        select_args, packages, wanted = check.packages_and_targets(cargo_args, members)
        if select_args != build_args:
            features = check.member_features(select_args, members)
            packages = {
                p
                for p in packages & listed
                if (check.ROOT_FEATURE in features.get(p, set()))
                == (check.ROOT_FEATURE in listed_features.get(p, set()))
            }
        for binary, (package, selector) in owner.items():
            if package not in packages or (wanted and selector not in wanted):
                continue
            ran.update(
                (binary, t)
                for t in binaries[binary]
                if check.selects(t, filters, skips, exact)
            )
    return {(b, t) for b, tests in binaries.items() for t in tests} - ran


def workflow_commands(workflow: Path):
    """(job, tokens) for every `cargo test` line of a workflow, like the PR's cargo_test_commands, but a line may
    start with environment assignments (`VAR=value cargo test ...`, as in release-build.yml)."""
    jobs = yaml.safe_load(workflow.read_text())["jobs"]
    for job, spec in jobs.items():
        for step in spec.get("steps", []):
            for line in step.get("run", "").replace("\\\n", " ").splitlines():
                try:
                    tokens = shlex.split(line)
                except ValueError:
                    continue
                while tokens and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", tokens[0]):
                    tokens = tokens[1:]
                if tokens[:2] == ["cargo", "test"] and "--list" not in tokens:
                    yield job, tokens


def ignored_runs(check, workflows, members):
    """Commands that run #[ignore] tests:
    (workflow:job, packages, wanted target selectors, filters, skips, exact, package features)."""
    runs = []
    features = {}
    for workflow in workflows:
        for job, tokens in workflow_commands(workflow):
            cargo_args, filters, skips, exact, ignored = check.selection(tokens)
            if not ignored or "--manifest-path" in cargo_args or "--no-run" in tokens:
                continue
            # `cargo test -p P NAME -- --ignored`: NAME is a test-name filter given before `--`.
            sel, names, args = [], [], iter(cargo_args)
            for arg in args:
                if arg in VALUE_OPTIONS:
                    sel += [arg, next(args)]
                elif arg.startswith("-"):
                    sel.append(arg)
                else:
                    names.append(arg)
            select_args, packages, wanted = check.packages_and_targets(sel, members)
            key = tuple(select_args)
            if key not in features:
                features[key] = check.member_features(select_args, members)
            runs.append(
                (
                    f"{workflow.name}:{job}",
                    packages,
                    wanted,
                    names + filters,
                    skips,
                    exact,
                    features[key],
                )
            )
    return runs


# `#[ignore]`, `#[ignore = "why"]` and `#[cfg_attr(<cond>, ignore = "why")]`.
IGNORE = re.compile(r'(?:#\[|cfg_attr\(.*?,\s*)ignore\b(?:\s*=\s*"((?:[^"\\]|\\.)*)")?')


def path_module(base: Path, path: Path, test: str) -> bool:
    """True if `path` is included as `#[path = "..."] mod <segment>` for a module segment of `test`."""
    segments = set(test.split("::")[:-1])
    for rs in sorted(p for p in base.rglob("*.rs") if "target" not in p.parts):
        lines = rs.read_text(errors="replace").splitlines()
        for i, line in enumerate(lines):
            m = re.match(r'\s*#\[path\s*=\s*"([^"]+)"\]', line)
            if not m or (rs.parent / m.group(1)).resolve() != path.resolve():
                continue
            for nxt in lines[i + 1 : i + 4]:
                mm = re.match(r"\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+(\w+)", nxt)
                if mm:
                    if mm.group(1) in segments:
                        return True
                    break
    return False


def ignore_reason(root: Path, source: str, name: str):
    """(file, reason or None) for each `fn name(` with an #[ignore] attribute in the package that owns `source`."""
    src = (root / source).resolve()
    base = next(
        d for d in src.parents if (d / "Cargo.toml").exists()
    )  # the package that owns the binary
    found = []
    fn_re = re.compile(
        rf"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?fn\s+{re.escape(name)}\s*\("
    )
    for path in sorted(p for p in base.rglob("*.rs") if "target" not in p.parts):
        lines = path.read_text(errors="replace").splitlines()
        for i, line in enumerate(lines):
            if not fn_re.match(line):
                continue
            # Attributes and comments directly above the fn, up to the previous item or a blank line.
            attrs = []
            j = i - 1
            while j >= 0 and i - j <= 12:
                prev = lines[j].strip()
                if not prev or prev.endswith(("}", ";", "{")):
                    break
                attrs.append(prev)
                j -= 1
            text = " ".join(reversed(attrs))
            m = IGNORE.search(text)
            if m:
                found.append(
                    (path.relative_to(root.resolve()), m.group(1) if m else None)
                )
    return found


def main() -> int:
    ap = argparse.ArgumentParser()
    for name in (
        "ws",
        "root",
        "others",
        "ws-ignored",
        "root-ignored",
        "others-ignored",
    ):
        ap.add_argument(f"--{name}", type=Path, required=True)
    ap.add_argument("--others-build", required=True)
    ap.add_argument("--root-build", required=True)
    ap.add_argument("--others-noroot", type=Path, required=True)
    ap.add_argument("--pr-body", type=Path, required=True)
    ap.add_argument("--extra-workflow", type=Path, action="append", default=[])
    ap.add_argument("--base-workflow", type=Path, required=True)
    ap.add_argument(
        "--workflow", type=Path, default=Path(".github/workflows/rust-ci.yml")
    )
    o = ap.parse_args()
    check = load_check()
    targets, tested = check.workspace_targets()
    members = set(tested)

    ws, root, others = (owned(check, p, targets) for p in (o.ws, o.root, o.others))
    print(f"CLAIM listed_ws {len(ws)}")
    print(f"CLAIM listed_root {len(root)}")
    print(f"CLAIM listed_others {len(others)}")

    # Tests that exist only in the root-account node build (not in the default build of the same binary).
    ws_keys = {(b, t) for _, b, t in ws}
    root_only = sorted((p, b, t) for p, b, t in root if (b, t) not in ws_keys)
    print(f"CLAIM root_only_node {len(root_only)}")

    # PR: "1,832 of 1,915 tests do not run in this build, 178 of them exist only in it" (base workflow).
    before_root = run_nowhere(
        check, o.root, o.root_build, o.base_workflow, members, targets
    )
    print(f"CLAIM root_nowhere_before {len(before_root)}")
    root_only_before = sorted(before_root - ws_keys)
    print(f"CLAIM root_only_nowhere_before {len(root_only_before)}")
    for (src, crate), t in root_only_before:
        print(f"  root_only_before: {src} {t}")
    # PR: "16 of their tests ran in no job before": other-package tests that exist only with the
    # root-account feature (absent from the same build without it) and that no base-workflow command of the
    # same build selects.
    noroot_keys = {(b, t) for _, b, t in owned(check, o.others_noroot, targets)}
    print(f"CLAIM listed_others_noroot {len(noroot_keys)}")
    before_others = run_nowhere(
        check, o.others, o.others_build, o.base_workflow, members, targets
    )
    print(f"CLAIM others_nowhere_before_same_build {len(before_others)}")
    others_new = sorted(before_others - noroot_keys)
    by_pkg = Counter(targets[b][0][0] for b, _ in others_new)
    print(
        f"CLAIM others_root_only_nowhere_before {len(others_new)} "
        + " ".join(f"{p}={n}" for p, n in sorted(by_pkg.items()))
    )
    for (src, crate), t in others_new:
        print(f"  others_new: {targets[(src, crate)][0][0]} {src} {t}")
    after_others = run_nowhere(
        check, o.others, o.others_build, o.workflow, members, targets
    )
    print(f"CLAIM others_nowhere_after {len(after_others)}")

    # Other packages: tests that exist only with the root-account features.
    others_only = sorted((p, b, t) for p, b, t in others if (b, t) not in ws_keys)
    by_pkg = Counter(p for p, _, _ in others_only)
    print(
        f"CLAIM others_only {len(others_only)} "
        + " ".join(f"{p}={n}" for p, n in sorted(by_pkg.items()))
    )
    for p, (src, crate), t in others_only:
        print(f"  others_only: {p} {src} {t}")

    # #[ignore] tests that no --ignored/--include-ignored command selects, over the three builds.
    # #[ignore] tests that no --ignored/--include-ignored command selects in a build where the test exists. A
    # command's build has the root-account feature on or off per package; a test exists with it on if the root or
    # other-packages listing has it, and with it off if the default or other-packages-without-root listing has it.
    runs = ignored_runs(check, [o.workflow, *o.extra_workflow], members)
    for job, packages, wanted, filters, skips, exact, _ in runs:
        print(
            f"  ignored-run: {job}: {sorted(packages)} {sorted(wanted)} {shlex.join(filters)} skip={skips}"
        )
    exists = {
        True: {(b, t) for _, b, t in root | others},
        False: ws_keys | noroot_keys,
    }
    ign_tests = set()
    for path in (o.ws_ignored, o.root_ignored, o.others_ignored):
        ign_tests |= owned(check, path, targets)
    unrun_keys = set()
    for pkg, binary, test in ign_tests:
        selector = targets[binary][0][1]
        hit = any(
            pkg in packages
            and (not wanted or selector in wanted)
            and (binary, test) in exists[check.ROOT_FEATURE in feats.get(pkg, set())]
            and check.selects(test, filters, skips, exact)
            for _, packages, wanted, filters, skips, exact, feats in runs
        )
        if not hit:
            unrun_keys.add((pkg, binary, test))
    unrun = sorted(unrun_keys)
    print(f"CLAIM ignored_listed {len(ign_tests)}")
    print(f"CLAIM ignored_in_no_job {len(unrun)}")

    repo = Path(".")
    with_reason = without = ambiguous = 0
    for pkg, (src, crate), test in unrun:
        name = test.rsplit("::", 1)[-1]
        found = ignore_reason(repo, src, name)
        if len(found) > 1 and len({r for _, r in found}) > 1:
            # Same fn name in several files: keep the one a #[path] mod on the test's module path includes.
            base = next(
                d for d in (repo / src).resolve().parents if (d / "Cargo.toml").exists()
            )
            found = [f for f in found if path_module(base, repo / f[0], test)] or found
        reasons = {r for _, r in found}
        if len(found) == 1 or len(reasons) == 1 and found:
            path, reason = found[0]
            if reason is None:
                without += 1
                print(f"  no-reason: {path} {test}")
            else:
                with_reason += 1
        else:
            ambiguous += 1
            print(f"  ambiguous: {src} {test} -> {[(str(p), r) for p, r in found]}")
    # The PR body's list: test names are the lines indented by 4 spaces inside its ```text block.
    block = o.pr_body.read_text().split("```text", 1)[1].split("```", 1)[0]
    pr_names = Counter(
        line.strip() for line in block.splitlines() if line.startswith("    ")
    )
    ours = Counter(t.rsplit("::", 1)[-1] for _, _, t in unrun)
    print(f"CLAIM pr_list_names {sum(pr_names.values())}")
    for name in sorted(set(ours - pr_names) | set(pr_names - ours)):
        print(f"  list-diff: {name} this run {ours[name]} PR list {pr_names[name]}")
    print(f"CLAIM list_diff {sum(((ours - pr_names) + (pr_names - ours)).values())}")
    print(f"CLAIM ignored_with_reason {with_reason}")
    print(f"CLAIM ignored_without_reason {without}")
    print(f"CLAIM ignored_ambiguous {ambiguous}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
