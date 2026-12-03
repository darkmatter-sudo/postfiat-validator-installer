#!/usr/bin/env python3
"""repoguard: read-only check of the GitHub-side supply-chain posture of public repositories.

Checks, per repository:
  G1  the default branch is covered by an ACTIVE ruleset that blocks force pushes (non_fast_forward) and branch
      deletion (deletion), and no ruleset providing those rules has bypass actors
  G2  secret scanning and secret scanning push protection are enabled
  G3  Dependabot (vulnerability) alerts are enabled
  G4  the README documents an install path that downloads install.sh from a raw URL pinned to a full 40-hex commit
      SHA and runs it only after `sha256sum -c` of a documented sha256; the pinned file must exist, match that
      hash and equal install.sh on the default branch. Every raw.githubusercontent.com file that install.sh itself
      downloads (comment lines ignored, $VAR/${VAR} resolved from plain VAR="..." assignments) must also be pinned
      to a full commit SHA, the script must run `sha256sum -c`, and each fetched file's sha256 must appear in the
      script. Not applicable (NA) when the default branch has no install.sh.

Read-only: only HTTP GET requests (GitHub REST API + raw.githubusercontent.com). With REPOGUARD_TOKEN set the API
calls are authenticated (G2/G3 are only visible to repository admins); the token is never printed. --fixtures FILE
replays recorded responses instead (offline, used by the tests).

Status per check: PASS, FAIL (open finding), NA, UNKNOWN (not visible with the current credentials).
Exit: 0 all PASS/NA, 1 any FAIL, 3 no FAIL but some UNKNOWN, 2 usage or fixture error.
"""

import argparse
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.request

API = "https://api.github.com"
RAW = "https://raw.githubusercontent.com"
RAW_MEDIA = "application/vnd.github.raw"
DEFAULT_REPOS = ["darkmatter-sudo/postfiat-validator-installer", "darkmatter-sudo/pft-ledger-stats"]
CHECKS = ["G1", "G2", "G3", "G4"]
G1_RULES = ["non_fast_forward", "deletion"]
SHA40 = re.compile(r"^[0-9a-f]{40}$")
HASH_LINE = re.compile(r"\b([0-9a-f]{64})\s+\*?install\.sh\b")
ASSIGN = re.compile(r'^\s*([A-Za-z_][A-Za-z0-9_]*)="([^"$]*(?:\$\{?[A-Za-z_][A-Za-z0-9_]*\}?[^"$]*)*)"\s*$')
VAR = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)")
RAW_URL = re.compile(re.escape(RAW) + r"/([^/\s\"']+)/([^/\s\"']+)/([^/\s\"']+)/([^\s\"']+)")
HEX64 = re.compile(r"\b[0-9a-f]{64}\b")


class FixtureError(Exception):
    pass


class Live:
    """GET-only HTTP client. Returns (status, body bytes)."""

    def __init__(self, token=None, timeout=20):
        self.token = token
        self.timeout = timeout

    def get(self, url, accept="application/vnd.github+json"):
        headers = {"User-Agent": "repoguard", "Accept": accept}
        if url.startswith(API):
            headers["X-GitHub-Api-Version"] = "2022-11-28"
            if self.token:
                headers["Authorization"] = f"Bearer {self.token}"
        req = urllib.request.Request(url, headers=headers, method="GET")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                return resp.status, resp.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()


class Fixtures:
    """Replays {url: {"status": int, "json": obj | "text": str}}; a URL missing from the file is an error."""

    def __init__(self, path):
        with open(path, encoding="utf-8") as fh:
            self.data = json.load(fh)

    def get(self, url, accept=None):
        if url not in self.data:
            raise FixtureError(f"no fixture for {url}")
        entry = self.data[url]
        if "json" in entry:
            body = json.dumps(entry["json"]).encode()
        else:
            body = entry.get("text", "").encode()
        return entry["status"], body


def get_json(src, url):
    status, body = src.get(url)
    try:
        return status, json.loads(body) if body else None
    except ValueError:
        return status, None


def get_text(src, url):
    status, body = src.get(url, accept=RAW_MEDIA)
    return status, body.decode("utf-8", "replace")


def row(repo, check, status, reason, detail=""):
    return {"repo": repo, "check": check, "status": status, "reason": reason, "detail": detail}


def check_g1(src, repo, branch):
    status, rules = get_json(src, f"{API}/repos/{repo}/rules/branches/{branch}")
    if status != 200 or not isinstance(rules, list):
        return row(repo, "G1", "UNKNOWN", "rules-unreadable", f"rules/branches/{branch} HTTP {status}")
    ids = {}
    for r in rules:
        if r.get("type") in G1_RULES:
            ids.setdefault(r["type"], set()).add(r.get("ruleset_id"))
    if not ids:
        return row(repo, "G1", "FAIL", "no-ruleset", f"no active ruleset rule protects {branch}")
    missing = [t for t in G1_RULES if t not in ids]
    if missing:
        return row(repo, "G1", "FAIL", "no-" + missing[0].replace("_", "-"), f"{branch} lacks rule {missing[0]}")
    used = sorted({i for s in ids.values() for i in s})
    for rid in used:
        status, rs = get_json(src, f"{API}/repos/{repo}/rulesets/{rid}")
        if status != 200 or not isinstance(rs, dict):
            return row(repo, "G1", "UNKNOWN", "ruleset-unreadable", f"ruleset {rid} HTTP {status}")
        if rs.get("enforcement") != "active":
            return row(repo, "G1", "FAIL", "not-active", f"ruleset {rid} enforcement={rs.get('enforcement')}")
        if "bypass_actors" not in rs:
            return row(repo, "G1", "UNKNOWN", "bypass-not-visible", f"ruleset {rid} bypass_actors hidden")
        if rs["bypass_actors"]:
            return row(repo, "G1", "FAIL", "bypass-actors", f"ruleset {rid} has {len(rs['bypass_actors'])}")
    return row(repo, "G1", "PASS", "ok", f"{branch}: {'+'.join(G1_RULES)} via ruleset {','.join(map(str, used))}")


def check_g2(repo, meta):
    sa = meta.get("security_and_analysis")
    if not isinstance(sa, dict):
        return row(repo, "G2", "UNKNOWN", "not-visible", "security_and_analysis needs admin credentials")
    scan = (sa.get("secret_scanning") or {}).get("status")
    push = (sa.get("secret_scanning_push_protection") or {}).get("status")
    if scan != "enabled":
        return row(repo, "G2", "FAIL", "secret-scanning-off", f"secret_scanning={scan}")
    if push != "enabled":
        return row(repo, "G2", "FAIL", "push-protection-off", f"secret_scanning_push_protection={push}")
    return row(repo, "G2", "PASS", "ok", "secret_scanning=enabled push_protection=enabled")


def check_g3(src, repo):
    status, _ = src.get(f"{API}/repos/{repo}/vulnerability-alerts")
    if status == 204:
        return row(repo, "G3", "PASS", "ok", "vulnerability-alerts HTTP 204 (enabled)")
    if status == 404:
        return row(repo, "G3", "FAIL", "alerts-off", "vulnerability-alerts HTTP 404 (disabled)")
    return row(repo, "G3", "UNKNOWN", "not-visible", f"vulnerability-alerts HTTP {status} (needs admin)")


def pinned_install(readme, repo):
    """-> (pinned refs, other refs, documented sha256s, gated) from the README text."""
    url = re.compile(re.escape(f"{RAW}/{repo}/") + r"([^/\s\"']+)/install\.sh")
    refs = url.findall(readme)
    pinned = sorted({r for r in refs if SHA40.match(r)})
    other = sorted({r for r in refs if not SHA40.match(r)})
    hashes = sorted(set(HASH_LINE.findall(readme)))
    gated = any(
        "sha256sum -c" in ln and "&&" in ln.split("sha256sum -c", 1)[1] and "bash install.sh" in ln.split("&&", 1)[1]
        for ln in readme.splitlines()
    )
    return pinned, other, hashes, gated


def installer_fetches(script):
    """-> sorted [(owner/name, ref, path)] of raw.githubusercontent.com URLs on non-comment lines of install.sh."""
    env, urls = {}, set()
    for ln in script.splitlines():
        if ln.lstrip().startswith("#"):
            continue
        line = VAR.sub(lambda m: env.get(m.group(1) or m.group(2), m.group(0)), ln)
        m = ASSIGN.match(line)
        if m:
            env[m.group(1)] = m.group(2)
        for owner, name, ref, path in RAW_URL.findall(line):
            urls.add((f"{owner}/{name}", ref, path))
    return sorted(urls)


def check_fetches(src, repo, script):
    """G4 second hop: None when every file install.sh downloads is SHA-pinned and sha256-checked, else a FAIL row."""
    fetches = installer_fetches(script)
    unpinned = [f"{r}@{ref}:{p}" for r, ref, p in fetches if not SHA40.match(ref)]
    if unpinned:
        return row(repo, "G4", "FAIL", "unpinned-fetch", f"install.sh downloads unpinned {','.join(unpinned)}")
    if fetches and "sha256sum -c" not in script:
        return row(repo, "G4", "FAIL", "fetch-unverified", f"{len(fetches)} download(s), no sha256sum -c")
    known = set(HEX64.findall(script))
    for r, ref, p in fetches:
        status, body = src.get(f"{RAW}/{r}/{ref}/{p}", accept="*/*")
        if status != 200:
            return row(repo, "G4", "FAIL", "fetch-missing", f"raw {r}/{ref[:12]}/{p} HTTP {status}")
        if hashlib.sha256(body).hexdigest() not in known:
            return row(repo, "G4", "FAIL", "fetch-unverified", f"sha256 of {r}/{ref[:12]}/{p} not in install.sh")
    return None


def check_g4(src, repo, branch):
    status, current = src.get(f"{API}/repos/{repo}/contents/install.sh?ref={branch}", accept=RAW_MEDIA)
    if status == 404:
        return row(repo, "G4", "NA", "no-installer", f"no install.sh on {branch}: the repo ships no install path")
    if status != 200:
        return row(repo, "G4", "UNKNOWN", "installer-unreadable", f"install.sh HTTP {status}")
    status, readme = get_text(src, f"{API}/repos/{repo}/contents/README.md?ref={branch}")
    if status != 200:
        return row(repo, "G4", "FAIL", "no-readme", f"README.md HTTP {status}")
    pinned, other, hashes, gated = pinned_install(readme, repo)
    if not pinned:
        refs = ",".join(other) or "none"
        return row(repo, "G4", "FAIL", "no-pinned-url", f"install.sh raw refs in README: {refs}")
    if len(pinned) > 1:
        return row(repo, "G4", "FAIL", "several-pins", f"README pins {len(pinned)} different SHAs")
    if len(hashes) != 1:
        return row(repo, "G4", "FAIL", "no-sha256", f"{len(hashes)} documented sha256 values for install.sh")
    if not gated:
        return row(repo, "G4", "FAIL", "not-gated", "no line runs bash install.sh only after sha256sum -c &&")
    sha, want = pinned[0], hashes[0]
    status, body = src.get(f"{RAW}/{repo}/{sha}/install.sh", accept="*/*")
    if status != 200:
        return row(repo, "G4", "FAIL", "pin-missing", f"raw {sha[:12]}/install.sh HTTP {status}")
    got = hashlib.sha256(body).hexdigest()
    if got != want:
        return row(repo, "G4", "FAIL", "hash-mismatch", f"pinned file sha256 {got[:16]}.. != README {want[:16]}..")
    if hashlib.sha256(current).hexdigest() != got:
        return row(repo, "G4", "FAIL", "pin-stale", f"install.sh on {branch} differs from pinned {sha[:12]}")
    bad = check_fetches(src, repo, body.decode("utf-8", "replace"))
    if bad:
        return bad
    n = len(installer_fetches(body.decode("utf-8", "replace")))
    return row(repo, "G4", "PASS", "ok", f"pinned {sha} sha256 {want}; {n} pinned+sha256 fetch(es) in install.sh")


def check_repo(src, repo):
    status, meta = get_json(src, f"{API}/repos/{repo}")
    if status != 200 or not isinstance(meta, dict):
        return [row(repo, c, "UNKNOWN", "repo-unreadable", f"repos/{repo} HTTP {status}") for c in CHECKS]
    branch = meta.get("default_branch", "main")
    return [check_g1(src, repo, branch), check_g2(repo, meta), check_g3(src, repo), check_g4(src, repo, branch)]


def summarize(rows):
    s = {"repos": len({r["repo"] for r in rows}), "checks": len(rows)}
    for k in ("PASS", "FAIL", "NA", "UNKNOWN"):
        s[k.lower()] = sum(r["status"] == k for r in rows)
    s["open"] = s["fail"]
    return s


def exit_code(s):
    return 1 if s["fail"] else 3 if s["unknown"] else 0


def render(rows, s, fmt):
    cols = ["repo", "check", "status", "reason", "detail"]
    if fmt == "json":
        return json.dumps({"summary": s, "rows": rows}, indent=1)
    if fmt == "tsv":
        return "\n".join(["\t".join(cols)] + ["\t".join(r[c] for c in cols) for r in rows])
    if fmt == "md":
        out = ["| " + " | ".join(cols) + " |", "|" + "---|" * len(cols)]
        out += ["| " + " | ".join(r[c].replace("|", "\\|") for c in cols) + " |" for r in rows]
        return "\n".join(out)
    lines = [f"{r['status']:<7} {r['check']} {r['repo']} {r['reason']}: {r['detail']}" for r in rows]
    return "\n".join(lines)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--repo", action="append", help="owner/name (repeatable); default: both darkmatter-sudo repos")
    ap.add_argument("--fixtures", help="replay recorded responses from this JSON file (offline)")
    ap.add_argument("--format", choices=["text", "tsv", "md", "json"], default="text")
    ap.add_argument("--anonymous", action="store_true", help="ignore REPOGUARD_TOKEN")
    a = ap.parse_args(argv)
    repos = a.repo or DEFAULT_REPOS
    if a.fixtures:
        src, mode = Fixtures(a.fixtures), "fixtures"
    else:
        token = None if a.anonymous else os.environ.get("REPOGUARD_TOKEN") or None
        src, mode = Live(token), "live " + ("authenticated" if token else "anonymous")
    try:
        rows = [r for repo in repos for r in check_repo(src, repo)]
    except FixtureError as e:
        print(f"repoguard: {e}", file=sys.stderr)
        return 2
    s = summarize(rows)
    print(render(rows, s, a.format), flush=True)
    if a.format != "json":
        print(f"SUMMARY mode={mode} " + " ".join(f"{k}={v}" for k, v in s.items()), file=sys.stderr)
    return exit_code(s)


if __name__ == "__main__":
    sys.exit(main())
