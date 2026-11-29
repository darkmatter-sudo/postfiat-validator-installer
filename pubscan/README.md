# pubscan: pre-publish leak scanner (`pft-pubscan`)

Node operators publish a lot: test logs, drill transcripts, evidence for Task Node, READMEs with sample
output. `pft-pubscan` checks this material before it goes public and flags values that should not be
published. It covers your hosts' public IPs, host and user names, home paths, alert (ntfy) topics,
`[validator_token]` blocks, seeds and private keys, local-timezone timestamps (which reveal location), and
redaction padding that gives away the length of a hidden value.

It is read-only and offline: Python 3 standard library only, no network traffic, it never writes a file,
never changes git state and never rewrites history. Findings name **only the rule, the file and the line**,
plus a fingerprint. The matched value itself is never printed.

| File | Purpose |
|---|---|
| `pft-pubscan` | wrapper; runs `pft_pubscan.py` with `python3 -I` from wherever the folder is (clone or install) |
| `pft_pubscan.py` | the scanner: modes `files`, `tree`, `staged`, `history`, `hash`, `rules`, `version` |
| `hooks/pre-commit` | git pre-commit hook: blocks a commit whose **added** lines contain a finding |
| `pubscan.conf.example` | annotated config: rules, skips, allowlists, private host values |
| `tests/test_pubscan.py` | pytest suite: clean fixture, one planted value per rule, allowlist forms, privacy, git modes |
| `tests/mutate.py` | mutation controls: every rule, guard and privacy step is disabled in turn; the suite must fail each time |
| `tests/hook-demo.sh` | hook demo in a throwaway repo: clean, blocked, fixed, pragma and fail-closed commits |
| `tests/run-tests.sh` | full suite: shellcheck, ruff check, ruff format --check, pytest, mutants, hook demo |
| `logs/` | recorded runs (see [Results](#results)) |

## Usage

```bash
pubscan/pft-pubscan files runlogs/my-task-01.log evidence/     # files and directories before you publish them
pubscan/pft-pubscan tree --repo . --rev HEAD                     # every file of a commit (what is public now)
pubscan/pft-pubscan --summary tree --repo .                      # per-rule counts only
pubscan/pft-pubscan --quiet staged --repo .                      # what the pre-commit hook runs
pubscan/pft-pubscan history --repo .                             # opt-in, PRIVATE: counts over every commit
pubscan/pft-pubscan history --repo . --details main~20..main     # PRIVATE: commit:path:line list for a range
pubscan/pft-pubscan --json tree --repo .                         # machine-readable
pubscan/pft-pubscan hash --lower my-hostname                     # hmac: form for a private config entry
pubscan/pft-pubscan rules                                        # rule ids
```

Output, one line per finding, then per-rule counts and a result line:

```text
status.log:2: public-ip fp=7d8e2e278c58
status.log:3: ntfy fp=b643eae27c4c
RESULT: FINDINGS - 2 finding(s) in 1 file(s) skipped: none -> exit 1
```

Exit codes: `0` no findings, `1` findings, `2` usage or config error (bad rule name, unreadable config or
machine id, not a git repo).

## Rules

| Rule | Flags | Does not flag |
|---|---|---|
| `public-ip` | globally routable IPv4; IPv6 in 2000::/3 (global unicast) | private, loopback, link-local, CGNAT, documentation ranges (192.0.2/24, 198.51.100/24, 203.0.113/24, 2001:db8::/32), multicast; dotted quads in a package-version or section-id context (`lib_6.9.7.1-2`, `8:6.9.11.60+dfsg`, `CIS 1.1.1.1`, `1.1.2.1.x`); `[allow] ips` |
| `host-name` | a configured host name, or this host's own (auto), as a whole token or FQDN prefix, case-insensitive | longer tokens that only contain it (`host-010` for `host-01`) |
| `user-name` | a configured user name, or the current/sudo user (auto), as a whole token | `root`, `ubuntu`, `admin`, `user`, `nobody`, `postfiat`, `runner`, `debian` are never auto-added |
| `home-path` | `/home/<name>` and `/Users/<name>` with a real-looking name | placeholders (`/home/<name>`, `/home/$USER`), names in `[allow] home_users` (globs; default `user username example you me operator name`) |
| `ntfy` | `https://ntfy.sh/<topic>` (plus `[host] ntfy_hosts`) with a concrete topic; a configured topic anywhere as a token | `<redacted>`, `$NTFY_TOPIC`, `docs`, `app`, `[allow] ntfy_topics` |
| `validator-token` | a `[validator_token]` or `[validation_seed]` section whose next content line is a base64-looking value (20+ chars) | placeholders (`<paste token here>`), a section followed by other content |
| `secret-key` | XRPL-family seeds that pass the base58 checksum (secp256k1 `s...` and ed25519 `sEd...`); `master_seed`/`seed`/`secret`/`private_key` fields with a hex (32+) or mixed-case-and-digit (20+) value; PEM private keys; GitHub tokens; ntfy access tokens | addresses (`r...`), base58-looking strings with a bad checksum, identifiers like `seed = generate_seed` |
| `utc-offset` | ISO and `git log` timestamps with a valid non-zero offset (`+01:00`, `+0100`, hours <= 14, minutes 00/30/45); a time followed by a zone abbreviation (`CET`, `CEST`, `CDT`, ...; `[pubscan] tz_abbrevs`) | `Z`, `+00:00`, `+0000`; time ranges such as `13:29-14:28` or `10:00-11:00` |
| `redaction-padding` | two or more rows (within 20 lines) where the same placeholder starts in the same column but is followed by a different number of spaces: the old column padding survived the redaction and leaks the hidden value's length | rows padded the same; tables more than `padding_window` lines apart |

## Fingerprints and private values

Each finding carries `fp=`, the first 12 hex characters of an HMAC-SHA256 of the matched value. The key is
derived from `/etc/machine-id` (`--machine-id FILE` to override). The same value gives the same
fingerprint on one host, so you can tell "the same leak in 40 files" from "40 different leaks", and you can't
recover or brute-force the value without that host's machine id. Fingerprints from two hosts don't match.

Host names, user names and ntfy topics are what you most need to catch and what you can least afford to
write into a committed config. A config can hold them as `hmac:` entries made with `pft-pubscan hash`
(`--lower` for host and user names). The scanner compares keyed hashes of each token, so the private config
never holds the plain value. These entries only work on the host that made them. Keep them in
`/etc/pft-pubscan.conf` (read automatically) or another file outside the repo (`--config`). With
`[host] auto = yes` (default) the scanner also adds this host's own name, FQDN, the current and sudo user,
and `$NTFY_TOPIC`, in memory only. `topic_env_files` reads `*TOPIC*=` values from env files you name.

## Config and allowlisting

Config files: every `--config FILE` given, otherwise `<repo>/.pubscan.conf` and `/etc/pft-pubscan.conf` if
present (later files add to earlier ones). See [`pubscan.conf.example`](pubscan.conf.example) for every key.
There are four ways to allow a false positive, narrowest first:

1. **Inline pragma** on the line itself: `# pubscan:allow=public-ip` (one or more rules, comma-separated) or
   `# pubscan:allow` (all rules). A pragma for one rule never hides another rule on the same line.
2. **`[allow] values`**: a specific value, as `sha256:<hex>` (portable, fine for third-party public values
   such as a public NTP server) or `hmac:<hex>` (host-keyed, for values you don't want readable).
3. **`[allow] ips`** (addresses or CIDRs), **`home_users`**, **`ntfy_topics`**.
4. **`[allow-paths]`**: `glob = rule rule ...` allows only the named rules in matching paths. Use it for test
   fixtures that plant synthetic values on purpose. `[pubscan] skip_paths` skips files entirely.

This repo's own [`../.pubscan.conf`](../.pubscan.conf) is a worked example: public resolvers, the synthetic
names in passwd fixtures, digests of six public NTS servers quoted in `timesync/logs`, and per-path
allowances for test fixtures that plant fake seeds, tokens and topics.

## Pre-commit hook

```bash
ln -s "$PWD/pubscan/hooks/pre-commit" .git/hooks/pre-commit     # from the repo root; or copy it and set PUBSCAN=
```

The hook runs `pft-pubscan --quiet staged`. That scans the staged version of each added, copied, modified or
renamed file (so multi-line rules see the full file) but reports only findings on lines the commit adds.
An old finding on a line you didn't touch never blocks an unrelated commit (use `tree` to find those). The
hook fails closed: a scanner error (exit 2, e.g. a typo in the config) blocks the commit too. After checking
that a finding is a false positive, prefer a pragma or an allowlist entry to `git commit --no-verify`.

## History mode (opt-in, private)

`history` walks `git log -p` (default `--all`, or the revision arguments you pass) and scans every line each
commit added. Its default output is **counts only**: per-rule totals, commits scanned and commits with
findings. It prints no paths, lines or commit ids, and starts with a `PRIVATE:` banner. `--details` lists
`commit:path:line: rule fp=` for your own follow-up. Never publish that output: it maps exactly where a value
can still be read in public history. pubscan never rewrites history. If a history hit matters (a live
secret), rotate the secret; deleting it from history doesn't help once it was public.

## Results

Recorded runs on the validator host, committed in `logs/`:

| Log | What |
|---|---|
| `logs/01-tests.log` | full suite: shellcheck, ruff check, ruff format --check, pytest, 41/41 mutants caught, hook demo |
| `logs/02-hook-demo.log` | hook demo on its own: 11/11 checks |
| `logs/03-head-scans.log` | HEAD scans of this repo and `pft-ledger-stats`: per-rule counts without allowlist, with allowlist before the fix commit, and after it |

HEAD scans of both public repos (found → fixed → verified). The true hits were operator host names and the
agent's user name in old published logs, local-timezone timestamps from early runs, and one redacted table
whose padding still showed the hidden names' lengths. They were redacted in place (`<redacted-host>`,
`<redacted-user>`, `<redacted-local-time>`, re-padded rows) in one commit per repo, and the re-scan of the
new HEAD is zero for every rule. The per-rule numbers are in `logs/03-head-scans.log`. History findings for
both repos were reviewed privately and are not published (see above).

## Limitations

- Text only: binary files (a NUL byte in the first 8 KiB) and files over `max_bytes` (5 MB) are skipped and
  counted as `skipped:`. Text inside images or archives isn't seen.
- Host and user names are only found if they're configured or auto-derived on the scanning host. Scan on
  each host, or put both hosts' names into the private config as `hmac:` entries (they only work on the host
  that made them). Names split across tokens (`pft agent`) or encoded aren't found.
- The IPv4 version/section heuristic can hide a real address written as `-1.2.3.4` or `CIS 1.2.3.4`. An IPv6
  address outside 2000::/3 or in an unusual form (`::ffff:a.b.c.d`) isn't flagged.
- `utc-offset` treats `HH:MM-HH:MM` (no seconds) as a time range, so `2026-11-29T10:00-05:00` isn't flagged.
- `redaction-padding` needs two or more rows with the same placeholder. A single padded row can't be judged.
- Seeds are checked by checksum and shape; a seed of an unknown format, or base64 secrets outside the listed
  fields and sections, aren't found. pubscan complements, and does not replace, the secret checks in
  [`../secrets`](../secrets) and the bundle sanitizer in [`../bundle`](../bundle).
- `staged` mode reports only added lines; `tree` and `history` are how you find what's already committed.
