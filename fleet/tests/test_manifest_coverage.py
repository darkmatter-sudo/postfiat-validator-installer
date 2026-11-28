"""Every install target on both hosts must be a fleet/manifest.tsv row (for that host's role) or a documented
fleet/coverage.tsv row, and pft-aptrust's default OFFPKG_ALLOW must agree with coverage.tsv.

fixtures/inventory-<role>.txt are read-only captures from the live hosts (see fleet/README.md, "Coverage"):
every regular file in /usr/local/bin and /usr/local/sbin, and every pft*/postfiat* file in /etc/systemd/system.

CLI (for live checks): python3 fleet/tests/test_manifest_coverage.py ROLE INVENTORY_FILE
prints one UNCOVERED line per path and exits 1 if there is any.
"""

import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
FLEET = os.path.dirname(HERE)
REPO = os.path.dirname(FLEET)
FIXTURES = os.path.join(HERE, "fixtures")
ROLES = ("validator", "sentry")
KINDS = ("installer", "guide", "operator", "generated", "external")
SCOPE = re.compile(
    r"^(/usr/local/s?bin/[^/]+|/etc/systemd/system/(pft|postfiat)[^/]*)$"
)
OFFPKG_DIRS = re.compile(r"^/usr/local/s?bin/")
MANIFEST = os.path.join(FLEET, "manifest.tsv")
COVERAGE = os.path.join(FLEET, "coverage.tsv")
APTRUST = os.path.join(REPO, "aptrust", "pft-aptrust.sh")


def rows(path):
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            if line.strip() and not line.startswith("#"):
                yield n, line.split()


def manifest(path=MANIFEST):
    """-> {install_path: set(roles)}"""
    out = {}
    for n, f in rows(path):
        assert len(f) == 5, f"manifest.tsv:{n}: want 5 columns, got {len(f)}"
        roles = set(ROLES) if f[4] == "both" else {f[4]}
        out.setdefault(f[2], set()).update(roles)
    return out


def coverage(path=COVERAGE):
    """-> {install_path: (kind, reason)}"""
    out = {}
    for n, f in rows(path):
        assert len(f) >= 3, f"coverage.tsv:{n}: want INSTALL_PATH KIND REASON"
        assert f[1] in KINDS, f"coverage.tsv:{n}: unknown KIND {f[1]}"
        assert f[0] not in out, f"coverage.tsv:{n}: duplicate {f[0]}"
        out[f[0]] = (f[1], " ".join(f[2:]))
    return out


def offpkg_allow(path=APTRUST):
    with open(path, encoding="utf-8") as fh:
        found = re.findall(r'^OFFPKG_ALLOW="([^"]*)"', fh.read(), re.MULTILINE)
    assert len(found) == 1, (
        f"want one default OFFPKG_ALLOW line in {path}, got {len(found)}"
    )
    return set(found[0].split())


def inventory(path):
    with open(path, encoding="utf-8") as fh:
        return [line.strip() for line in fh if line.strip()]


def uncovered(role, paths, man=None, cov=None):
    """Paths that are neither a manifest row for ROLE nor a coverage.tsv row, sorted."""
    man = manifest() if man is None else man
    cov = coverage() if cov is None else cov
    return sorted(p for p in paths if role not in man.get(p, ()) and p not in cov)


# ---------- tests ----------


def test_live_inventories_are_covered():
    for role in ROLES:
        paths = inventory(os.path.join(FIXTURES, f"inventory-{role}.txt"))
        assert len(paths) > 100, (
            f"{role}: inventory looks truncated ({len(paths)} paths)"
        )  # presence control
        assert all(SCOPE.match(p) for p in paths), (
            f"{role}: inventory has paths outside the scope"
        )
        assert uncovered(role, paths) == [], (
            f"{role}: install targets without manifest/coverage rows"
        )


def test_failing_control_names_each_uncovered_path():
    paths = inventory(os.path.join(FIXTURES, "inventory-control-fail.txt"))
    assert (
        uncovered("sentry", paths)
        == [
            "/etc/systemd/system/pft-stray.service",
            "/usr/local/bin/pft-dnsaudit-old",
            "/usr/local/bin/pft-retention",  # a validator-only manifest row found on the sentry
        ]
    )


def test_passing_control_is_clean():
    paths = inventory(os.path.join(FIXTURES, "inventory-control-pass.txt"))
    assert len(paths) >= 4
    assert uncovered("sentry", paths) == []


def test_removing_a_row_is_detected():
    """The same check with pft-coredump's manifest row removed (= main e01578f) must name it on both hosts."""
    man = manifest()
    man.pop("/usr/local/bin/pft-coredump")
    for role in ROLES:
        paths = inventory(os.path.join(FIXTURES, f"inventory-{role}.txt"))
        assert "/usr/local/bin/pft-coredump" in uncovered(role, paths, man=man)


def test_coredump_is_a_manifest_row_for_both_roles():
    assert manifest().get("/usr/local/bin/pft-coredump") == set(ROLES)


def test_coverage_rows_are_not_manifest_rows():
    both = sorted(set(coverage()) & set(manifest()))
    assert both == [], "a path is both tracked by pft-fleet and documented as untracked"


def test_coverage_rows_have_reasons_and_are_in_scope():
    for path, (_kind, reason) in coverage().items():
        assert SCOPE.match(path), f"{path}: outside the inventory scope"
        assert len(reason) >= 10, f"{path}: reason too short"


def test_offpkg_allow_matches_coverage():
    """aptrust only audits /usr/local/{bin,sbin}: those non-generated coverage rows must be allowlisted there."""
    cov = coverage()
    want = {
        p
        for p, (kind, _r) in cov.items()
        if OFFPKG_DIRS.match(p) and kind != "generated"
    }
    have = offpkg_allow()
    assert sorted(want - have) == [], (
        "coverage.tsv rows missing from pft-aptrust's default OFFPKG_ALLOW"
    )
    assert sorted(have - want) == [], "OFFPKG_ALLOW paths without a coverage.tsv reason"
    assert (
        "/usr/local/bin/postfiat-healthcheck" in have
    )  # the guide-installed file (sentry)


def test_manifest_rows_are_well_formed():
    seen = {}
    for n, f in rows(MANIFEST):
        _addon, repo_path, install_path, mode, role = f
        assert os.path.isfile(os.path.join(REPO, repo_path)), (
            f"manifest.tsv:{n}: {repo_path} missing"
        )
        assert re.fullmatch(r"0[0-7]{3}", mode), f"manifest.tsv:{n}: bad mode {mode}"
        assert role in ROLES + ("both",), f"manifest.tsv:{n}: bad role {role}"
        if OFFPKG_DIRS.match(install_path):
            assert mode == "0755", (
                f"manifest.tsv:{n}: {install_path} is an executable, want 0755"
            )
        roles = set(ROLES) if role == "both" else {role}
        overlap = seen.get(install_path, set()) & roles
        assert not overlap, (
            f"manifest.tsv:{n}: {install_path} listed twice for {sorted(overlap)}"
        )
        seen.setdefault(install_path, set()).update(roles)


def main(argv):
    if len(argv) != 3 or argv[1] not in ROLES:
        print(f"usage: {argv[0]} {{{'|'.join(ROLES)}}} INVENTORY_FILE", file=sys.stderr)
        return 65
    paths = inventory(argv[2])
    man, cov = manifest(), coverage()
    bad = uncovered(argv[1], paths, man, cov)
    for p in bad:
        print(f"UNCOVERED {p}")
    n_man = sum(1 for p in paths if argv[1] in man.get(p, ()))
    n_cov = sum(1 for p in paths if p in cov)
    print(
        f"COVERAGE {argv[1]}: {len(paths)} paths, {n_man} manifest, {n_cov} coverage.tsv, {len(bad)} uncovered"
    )
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
