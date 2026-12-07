#!/bin/bash
# runner-watch.sh: Pushover alert when a self-hosted GitHub Actions runner stays offline, and again when it's back.
# Run every 15 minutes on the server by the User Scripts entry "runner-watch" (which fetches this file from main).
#
# For each repo benchwarmer serves (appdata/benchwarmer/benchwarmer.yaml): every runner that isn't benchwarmer's
# (windows-runner, mac-runner...) must be online, and benchwarmer must have at least one runner online (it keeps
# `warm` idle ones). A problem seen on two checks in a row (15+ minutes) alerts once; its recovery alerts once.
# Uses GH_RUNNER_TOKEN and the Pushover keys from the server .env; state in /mnt/user/appdata/runner-watch.
set -euo pipefail
env=/mnt/user/appdata/env/.env
get() { grep "^$1=" "$env" | cut -d= -f2-; }
owner=jamespatedev
config=/mnt/user/appdata/benchwarmer/benchwarmer.yaml
state=/mnt/user/appdata/runner-watch
mkdir -p "$state"
touch "$state/prev" "$state/alerted"

notify() {
  curl -sf -o /dev/null --form-string "token=$(get PUSHOVER_TOKEN)" --form-string "user=$(get PUSHOVER_USER)" \
    --form-string "title=Runners" --form-string "message=$1" https://api.pushover.net/1/messages.json || true
}

# The repo names under `repos:` in benchwarmer's config.
repos=$(awk '/^repos:/ {f=1; next} f && /^[^ #]/ {f=0} f && /^  [A-Za-z0-9._-]+:/ {sub(/^  /, ""); sub(/:.*/, ""); print}' "$config")
token=$(get GH_RUNNER_TOKEN)

now=$(mktemp)
trap 'rm -f "$now"' EXIT
for repo in $repos; do
  if ! json=$(curl -sf -H "Authorization: Bearer $token" -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/$owner/$repo/actions/runners?per_page=100"); then
    echo "$repo: can't list runners (GitHub API or token)" >> "$now"
    continue
  fi
  echo "$json" | jq -r --arg r "$repo" \
    '.runners[] | select((.name | startswith("bw-")) | not) | select(.status != "online") | "\($r): \(.name) offline"' >> "$now"
  if [ "$(echo "$json" | jq '[.runners[] | select((.name | startswith("bw-")) and .status == "online")] | length')" -eq 0 ]; then
    echo "$repo: no benchwarmer runner online" >> "$now"
  fi
done
sort -u -o "$now" "$now"

# Seen now and last time, and not yet alerted: alert. Alerted before and gone now: recovered.
new=$(comm -12 "$now" "$state/prev" | comm -23 - "$state/alerted")
back=$(comm -23 "$state/alerted" "$now")
[ -z "$new" ] || notify "Offline 15+ min:
$new"
[ -z "$back" ] || notify "Resolved:
$back"
{ comm -12 "$state/alerted" "$now"; [ -z "$new" ] || echo "$new"; } | sort -u > "$state/alerted.tmp"
mv "$state/alerted.tmp" "$state/alerted"
cp "$now" "$state/prev"
