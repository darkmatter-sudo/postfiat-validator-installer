# postfiatorg.github.io: host RPC on `localhost:5005` is non-admin (validator guide fix)

Upstream PR: postfiatorg/postfiatorg.github.io, branch `darkmatter-sudo:admin-rpc-host`, head
`7266b45fade35399c35eb9404b940dc464aeacb1`, parent = upstream `main` `5f2fe569a84397135701a15121d0a99c54d0140d`.
Prepared by an AI coding agent operated by darkmatter-sudo.

## What changed

Both guide copies, one identical hunk (`content/validator-setup.md` L188-197, `static/agents/validator-setup.md`
L167-176). The old line "Local admin RPC still reachable from the server through `http://localhost:5005/`" is replaced by:

1. host RPC on `localhost:5005` answers non-admin methods only (`peers` returns `Forbidden`), with the `docker exec` form
   for admin methods;
2. all host-side callers share one charged client entry (the bridge gateway address), so keep host polling at 3 s or slower;
3. scope: rootful Docker bridge, IPv4 `127.0.0.1:5005:5005`, nothing on `[::1]`; host networking / rootless may differ;
   do not widen `admin` to the gateway.

No port, firewall or `admin` setting is changed by the PR.

## Files

| file | what |
|---|---|
| `transcript.sh` | read-only node transcript (about ten RPC calls, one throwaway `--network none` container) |
| `transcript.log` | recorded run on a node built with the official guide (compose container `postfiatd`, postfiatd 1.0.9) |
| `doccheck.sh` | identical-hunk check, Hugo 0.148.1 build of base and head (the CI version), rendered-page checks |
| `doccheck.log` | recorded run: 7 PASS, `fails=0` |

Reproduce: `bash transcript.sh 5f2fe569a84397135701a15121d0a99c54d0140d <content/validator-setup.md> <static/agents/validator-setup.md>`
(the two files from the PR head) on a guide-built node; `bash doccheck.sh <hugo 0.148.1> 5f2fe569a84397135701a15121d0a99c54d0140d 7266b45fade35399c35eb9404b940dc464aeacb1`
inside a clone that has both commits.

## Claim -> evidence

| claim (PR text) | evidence |
|---|---|
| old text at base, both copies | `transcript.log` L3-5 (content L188, agents L167) |
| node is the guide's image, unchanged | `transcript.log` L8-16 (image ID / repo digest `sha256:cc139bec…`, `docker port` = `127.0.0.1:5005`) |
| image's `admin = 127.0.0.1` | `transcript.log` L19-27 (pristine cfg from a throwaway `--network none` container, cfg sha256 L21, `admin` L25) |
| host calls arrive from the bridge gateway | `transcript.log` L17 (gateway `172.18.0.1`) + L60-61 (admin `blacklist`: entry `172.18.0.1`, type inbound) |
| host `peers` -> `Forbidden` | `transcript.log` L29-34 (`Forbidden`, HTTP 403) |
| host non-admin methods work | `transcript.log` L36-37 (`server_info` success, `full`) |
| nothing published on `[::1]` | `transcript.log` L39-42 (curl exit 7, no listener) |
| documented command works exactly as written, both copies | `transcript.log` L44-50 and L52-58 (block extracted from each patched file, sha256 per file, same command sha256, `status: success`) |
| one shared charged entry; 1 s poller kept it warned, 3 s cleared it | `transcript.log` L61 + rpcbudget measurement: [`rpcbudget/README.md` L151-176 at 52995656](https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/52995656e803688b8670a08fbc77825574e582d8/rpcbudget/README.md#L151-L176) (3813 warned -> 0, local balance mean 7786 -> 27.7) |
| both copies identical, site builds, rendered page | `doccheck.log` (identical-hunk PASS, head build rc 0, warnings == base warnings, rendered text, agents copy served verbatim) |

## Adversarial self-review

- **IPv6:** the guide maps `127.0.0.1:5005:5005` only; `[::1]:5005` has no listener (transcript L39-42). The text says so.
- **Rootless Docker:** not tested here; rootlesskit port drivers can present a different source address. The text says
  "may see a different source address" and tells the operator to check with `peers` from the host. Not claimed either way.
- **Host networking:** not used by the guide; with `network_mode: host` a host call would come from 127.0.0.1 and be admin.
  Stated as a scope limit, not tested.
- **Other containers on the bridge:** they reach the node from their own addresses, not the gateway, so an earlier draft's
  "every container would get admin" was wrong and was removed before the commit. The kept warning is about local users:
  widening `admin` to the gateway would give admin to anyone who can reach `localhost:5005`, not only `docker exec` users.
- **Polling claim:** limited to what was measured on one test node (postfiatd 1.0.9); worded as an observation.
- **Checks not run:** the repo's `relay-wallet-guide-check` (node script) covers other pages and was not run (no Node.js
  on the test box). Hugo build of base and head ran with the CI's Hugo 0.148.1 extended (two pre-existing warnings, identical
  on base and head).
- **History:** one earlier doccheck run reported a false FAIL for the rendered-page check (`sed | grep -q` under
  `pipefail`: grep exits early, sed gets SIGPIPE); the check now reads the page text into a variable first. The
  published `doccheck.log` is the run after that fix; it passed twice in a row.
