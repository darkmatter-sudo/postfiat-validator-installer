#!/usr/bin/env bash
# Copy the task_6de7 run logs into imagescan/logs/ with one extra, line-preserving redaction on top of the
# recorders' own (user, home, hosts, IPs, topics): per-image scan results of the live hosts. Lines of the form
#   pft_imagescan_fixable_high_critical{host="H",image="I",in_use="U"} N
# become
#   pft_imagescan_fixable_high_critical{host="H",image=<redacted>} <redacted: per-image finding count>
# and the state of the pre-existing PFTImagescanFixableHighCritical rule becomes state=<redacted>. Every other byte
# is unchanged and no line is added or removed, so log:line references match the raw recordings.
#   bash imagescan/drill/renew-publish.sh SRC_DIR NAME=DEST [NAME=DEST ...]
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
src="${1:?SRC_DIR}"; shift
for pair in "$@"; do
  in="$src/${pair%%=*}"; out="imagescan/logs/${pair#*=}"
  sed -E \
    -e 's/^(.*pft_imagescan_fixable_high_critical\{host="[a-z]+"),image="[^"]*",in_use="[a-z]+"\} [0-9]+$/\1,image=<redacted>} <redacted: per-image finding count>/' \
    -e 's/(PFTImagescanFixableHighCritical .*)state=[a-z]+/\1state=<redacted>/' \
    "$in" > "$out"
  [ "$(wc -l < "$in")" = "$(wc -l < "$out")" ] || { echo "line count changed: $out"; exit 1; }
  echo "$out: $(wc -l < "$out") lines, $(diff "$in" "$out" | grep -c '^>' || true) lines redacted"
done
