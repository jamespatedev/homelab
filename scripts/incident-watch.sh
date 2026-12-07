#!/usr/bin/env bash
# incident-watch.sh: finds problems worth an agent and starts a triage agent for each, in an "incident-<key>" tab of
# the scheduled-agents Rex session (~/.local/bin/scheduled-agent, instructions incidents/triage.md). The agent
# investigates read-only, proposes a fix, sends a Pushover and waits for James. Runs on codevm every 5 minutes
# (incident-watch.timer in the dotfiles); see incidents/README.md.
#
# Checks: CI failures on main or a release tag (any jamespatedev repo), self-hosted runners offline (1 h; benchwarmer
# with none online: 30 min), containers restarting / unhealthy / exited with an error under a restart policy
# (15 min), disk SMART error counters going up (hourly, skipping spun-down disks).
# Guards: nothing within 20 min of codevm or the server booting, nothing while `maint` is on, nothing when the server
# is unreachable; one agent per problem key per 6 h; at most 3 agents a day; 5+ container problems at once are one
# Pushover, not five agents.
set -uo pipefail
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"
repo_dir=$(cd "$(dirname "$0")/.." && pwd)
state=${XDG_STATE_HOME:-$HOME/.local/state}/incidents
mkdir -p "$state/firstseen" "$state/lastagent"
touch "$state/agents.log" "$state/ci-seen"
now=$(date +%s)
today=$(date +%F)
owner=jamespatedev
log() { echo "$(date '+%F %T') $*" >> "$state/log"; }
notify() { printf '%s' "$2" | "$repo_dir/scripts/notify.sh" "$1" || log "notify failed: $1"; }
srv() { ssh -o BatchMode=yes -o ConnectTimeout=10 homelab.home "$@"; }

# Guards.
[ "$(cut -d. -f1 /proc/uptime)" -ge 1200 ] || exit 0
if [ -f "$state/maint-until" ] && [ "$now" -lt "$(cat "$state/maint-until")" ]; then exit 0; fi
if ! up=$(srv 'cut -d. -f1 /proc/uptime'); then log "server unreachable: skipping"; exit 0; fi
[ "$up" -ge 1200 ] || exit 0

seen_keys=()

# Start (or skip) a triage agent for KEY.
escalate() {
  local key=$1 summary=$2 details=$3
  local last=0
  [ -f "$state/lastagent/$key" ] && last=$(cat "$state/lastagent/$key")
  if [ $((now - last)) -lt 21600 ]; then return; fi
  if [ "$(grep -c "^$today " "$state/agents.log")" -ge 3 ]; then
    if [ ! -f "$state/cap-$today" ]; then
      touch "$state/cap-$today"
      notify "Incident" "Daily cap (3 agents) reached; not starting one for: $summary"
    fi
    log "cap reached, skipped $key"
    return
  fi
  local file="$state/$key.md"
  { cat "$repo_dir/incidents/triage.md"; printf '\n## This incident\n\nKey: `%s`\nSummary: %s\nDetected: %s\n\n```\n%s\n```\n' \
      "$key" "$summary" "$(date '+%F %T %Z')" "$details"; } > "$file"
  if scheduled-agent "incident-$key" "$repo_dir" "$file" "Incident: $summary" >/dev/null; then
    echo "$now" > "$state/lastagent/$key"
    echo "$today $key" >> "$state/agents.log"
    log "agent started: $key ($summary)"
    notify "Incident" "$summary
Agent started: tab incident-$key (scheduled-agents)."
  else
    log "agent failed to start: $key"
    notify "Incident" "$summary
(Couldn't start the agent: see ~/.local/state/incidents/log on codevm.)"
  fi
}

# A problem that has to persist DELAY seconds before it escalates.
problem() {
  local key=$1 delay=$2 summary=$3 details=$4
  seen_keys+=("$key")
  [ -f "$state/firstseen/$key" ] || echo "$now" > "$state/firstseen/$key"
  if [ $((now - $(cat "$state/firstseen/$key"))) -ge "$delay" ]; then escalate "$key" "$summary" "$details"; fi
}

slug() { tr '[:upper:]' '[:lower:]' <<<"$1" | tr -c 'a-z0-9\n' '-' | tr -s '-' | sed 's/^-//; s/-$//'; }

# CI: the newest completed run of each workflow on main or a v* tag, in the last 24 h, that failed.
first_ci=$([ -s "$state/ci-seen" ] && echo no || echo yes)
for r in $(gh repo list "$owner" --no-archived --limit 200 --json nameWithOwner --jq '.[].nameWithOwner' 2>/dev/null); do
  runs=$(gh run list -R "$r" --limit 30 --json databaseId,workflowName,headBranch,status,conclusion,createdAt,url 2>/dev/null) || continue
  echo "$runs" | jq -r --arg since "$(date -u -d '24 hours ago' +%FT%TZ)" '
      [.[] | select(.status == "completed" and (.headBranch == "main" or (.headBranch | test("^v[0-9]"))))]
      | group_by(.workflowName + "|" + .headBranch) | map(max_by(.createdAt))[]
      | select(.conclusion == "failure" and .createdAt >= $since)
      | [.databaseId, .workflowName, .headBranch, .url] | @tsv' |
  while IFS=$'\t' read -r id wf branch url; do
    grep -qx "$id" "$state/ci-seen" && continue
    echo "$id" >> "$state/ci-seen"
    [ "$first_ci" = yes ] && continue   # first run: remember existing failures, don't escalate them
    failed=$(gh run view "$id" -R "$r" --json jobs --jq '.jobs[] | select(.conclusion == "failure") | "\(.name): \([.steps[] | select(.conclusion == "failure") | .name] | join(", "))"' 2>/dev/null)
    escalate "ci-$(slug "${r#*/}-$wf")" "CI failed: ${r#*/} $wf ($branch)" "Repo: $r
Workflow: $wf
Branch/tag: $branch
Run: $url
Failed: $failed"
  done
done
[ -s "$state/ci-seen" ] || echo "seeded" > "$state/ci-seen"

# Runners, for each repo benchwarmer serves.
bw_config="$repo_dir/appdata/benchwarmer/benchwarmer.yaml"
for repo in $(awk '/^repos:/ {f=1; next} f && /^[^ #]/ {f=0} f && /^  [A-Za-z0-9._-]+:/ {sub(/^  /, ""); sub(/:.*/, ""); print}' "$bw_config"); do
  json=$(gh api "repos/$owner/$repo/actions/runners?per_page=100" 2>/dev/null) || continue
  for name in $(echo "$json" | jq -r '.runners[] | select((.name | startswith("bw-")) | not) | select(.status != "online") | .name'); do
    problem "runner-$(slug "$name")" 3600 "Runner offline: $name" "Repo: $owner/$repo
Runner $name has been offline for an hour or more (GitHub reports status offline)."
  done
  if [ "$(echo "$json" | jq '[.runners[] | select((.name | startswith("bw-")) and .status == "online")] | length')" -eq 0 ]; then
    problem "runner-bw-$(slug "$repo")" 1800 "No benchwarmer runner online for $repo" "benchwarmer (container benchwarmer on Unraid) has had no runner online for $owner/$repo for 30 minutes."
  fi
done

# Containers.
ignore=$(grep -v -E '^\s*(#|$)' "$repo_dir/incidents/ignore-containers" 2>/dev/null || true)
containers=$(srv 'docker inspect -f "{{.Name}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{.HostConfig.RestartPolicy.Name}}|{{.State.ExitCode}}" $(docker ps -aq)' 2>/dev/null || true)
bad=()
while IFS='|' read -r name status health policy code; do
  name=${name#/}
  [ -n "$name" ] || continue
  grep -qx "$name" <<<"$ignore" && continue
  why=""
  [ "$status" = restarting ] && why="restart loop"
  [ "$health" = unhealthy ] && why="unhealthy"
  if [ "$status" = exited ] && { [ "$policy" = always ] || [ "$policy" = unless-stopped ]; } && \
     [ "$code" != 0 ] && [ "$code" != 137 ] && [ "$code" != 143 ]; then why="exited with code $code"; fi
  [ -n "$why" ] && bad+=("$name|$why")
done <<<"$containers"
if [ "${#bad[@]}" -ge 5 ]; then
  seen_keys+=(containers-many)
  if [ ! -f "$state/firstseen/containers-many" ]; then
    echo "$now" > "$state/firstseen/containers-many"
    notify "Incident" "${#bad[@]} containers failing at once (no agents started): $(printf '%s ' "${bad[@]%%|*}")"
  fi
else
  for b in "${bad[@]}"; do
    name=${b%%|*} why=${b#*|}
    problem "container-$(slug "$name")" 900 "Container $name: $why" "Container: $name (Unraid)
Problem: $why, for 15 minutes or more
$(srv "docker inspect -f '{{.State.Status}} since {{.State.StartedAt}}, restarts {{.RestartCount}}' $name; docker logs --tail 30 $name 2>&1" 2>/dev/null)"
  done
fi

# Disk SMART error counters, hourly. -n standby: a spun-down disk is skipped, not woken.
if [ ! -f "$state/smart-last" ] || [ $((now - $(cat "$state/smart-last"))) -ge 3600 ]; then
  echo "$now" > "$state/smart-last"
  current=$(srv 'for d in /dev/sd? /dev/nvme?n1; do out=$(smartctl -n standby -i -A "$d" 2>/dev/null) || continue; s=$(echo "$out" | awk -F: "/Serial Number/{gsub(/ /,\"\",\$2); print \$2}"); [ -n "$s" ] || continue; echo "$out" | awk -v s="$s" -v d="$d" "\$1==5||\$1==197||\$1==198||\$1==199 {print s, d, \$2, \$10} /Media and Data Integrity Errors/ {print s, d, \"Media_Errors\", \$NF}"; done' 2>/dev/null || true)
  if [ -n "$current" ]; then
    if [ -f "$state/smart-baseline" ]; then
      changes=$(awk 'NR==FNR {base[$1" "$3]=$4; next} ($1" "$3) in base && $4+0 > base[$1" "$3]+0 {print $1, $2, $3, base[$1" "$3], "->", $4}' "$state/smart-baseline" - <<<"$current")
      for serial in $(awk '{print $1}' <<<"$changes" | sort -u); do
        escalate "smart-$(slug "$serial")" "SMART errors up on $(awk -v s="$serial" '$1==s {print $2; exit}' <<<"$changes") ($serial)" "$(grep "^$serial " <<<"$changes")"
      done
    fi
    # Keep the newest value per disk and attribute, including disks that were asleep this time.
    { [ -f "$state/smart-baseline" ] && cat "$state/smart-baseline"; echo "$current"; } |
      awk '{v[$1" "$3]=$0} END {for (k in v) print v[k]}' | sort > "$state/smart-baseline.tmp"
    mv "$state/smart-baseline.tmp" "$state/smart-baseline"
  fi
fi

# Problems that cleared reset their persistence clock.
for f in "$state"/firstseen/*; do
  [ -e "$f" ] || continue
  k=$(basename "$f")
  printf '%s\n' "${seen_keys[@]}" | grep -qx "$k" || rm -f "$f"
done
