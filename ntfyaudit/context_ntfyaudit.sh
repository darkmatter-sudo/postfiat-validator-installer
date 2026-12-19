#!/usr/bin/env bash
# context_ntfyaudit: print this host's classifier context as JSON (task step 3) - the values that are sensitive
# only because they belong to THIS host, so redact_ntfyaudit.py cannot know them from a pattern:
#   hostnames  short and full host name (hostname -s / -f) and /etc/hostname
#   usernames  login accounts: uid >= 1000 with a shell that is not nologin/false (service accounts such as
#              pft-exporter share their name with images and units, so they are not "local usernames")
#   secrets    every ntfy topic and token a sender on this host reads: NTFY_TOPIC / NTFY_TOKEN values and the topic
#              (last path segment) of NTFY_URL in /etc/*.env, /etc/*/*.env, the alert bridge's
#              ~/.config/pft-alerts/ntfy.env of each login account, and any file in NTFYAUDIT_EXTRA_ENV
#              (space-separated)
# Usage: sudo ./context_ntfyaudit.sh > context.json        (keep it 0600: it holds the topics)
#        ./context_ntfyaudit.sh --merge A.json B.json ...   union of several hosts' contexts
# The values are never printed anywhere but this JSON; the summary on stderr has counts only.
# Exit: 0 ok, 2 usage / not root / a value set is empty (no hostname would mean no hostname check at all).

set -uo pipefail
export LC_ALL=C

die() { echo "context_ntfyaudit: $*" >&2; exit 2; }

if [ "${1:-}" = --merge ]; then
  shift
  [ $# -ge 1 ] || die "--merge needs at least one file"
  jq -s '{hostnames: (map(.hostnames) | add | unique), usernames: (map(.usernames) | add | unique),
          secrets: (map(.secrets) | add | unique)}' "$@" || die "merge failed"
  exit 0
fi
[ $# -eq 0 ] || die "usage: sudo $0 | $0 --merge A.json B.json ..."
[ "$(id -u)" = 0 ] || die "run as root (the env files are root-only)"

hosts="$( { hostname -s; hostname -f; cat /etc/hostname 2>/dev/null; } | tr -d ' ' | grep -v '^$' | sort -u)"
users="$(getent passwd | awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ { print $1 }' | sort -u)"
homes="$(getent passwd | awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ { print $6 }')"

files=()
for f in /etc/*.env /etc/*/*.env ${NTFYAUDIT_EXTRA_ENV:-}; do [ -f "$f" ] && files+=("$f"); done
while IFS= read -r h; do
  [ -n "$h" ] && [ -f "$h/.config/pft-alerts/ntfy.env" ] && files+=("$h/.config/pft-alerts/ntfy.env")
done <<<"$homes"

secrets="$(
  for f in "${files[@]}"; do
    sed -n -E 's/^[[:space:]]*(export[[:space:]]+)?NTFY_(TOPIC|TOKEN)=["'\'']?([^"'\'' ]+)["'\'']?[[:space:]]*$/\3/p' "$f"
    sed -n -E 's/^[[:space:]]*(export[[:space:]]+)?NTFY_URL=["'\'']?([^"'\'' ]+)["'\'']?[[:space:]]*$/\2/p' "$f" \
      | sed -E 's|/+$||; s|.*/||'
  done | grep -v '^$' | grep -vF '$' | sort -u
)"

[ -n "$hosts" ] || die "no host name found"
[ -n "$users" ] || die "no login account found"
[ -n "$secrets" ] || die "no ntfy topic/token found in ${#files[@]} env file(s)"

jq -n --arg h "$hosts" --arg u "$users" --arg s "$secrets" \
  '{hostnames: ($h | split("\n")), usernames: ($u | split("\n")), secrets: ($s | split("\n"))}'
echo "context: hostnames=$(wc -l <<<"$hosts") usernames=$(wc -l <<<"$users") secrets=$(wc -l <<<"$secrets") env_files=${#files[@]}" >&2
