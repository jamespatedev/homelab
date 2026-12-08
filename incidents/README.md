# Incidents

`scripts/incident-watch.sh` runs on codevm every 5 minutes (`incident-watch.timer`, in the dotfiles). When a problem
is worth a look it starts a triage agent: an interactive Claude Code session in an `incident-<key>` tab of the
`scheduled-agents` Rex session, with Remote Control on and `triage.md` plus the incident's details as its first
message. The agent investigates read-only, proposes a fix, sends a Pushover and waits; James approves fixes there.
When there's nothing to do (already cleared, a one-off, a false alarm) or once an approved fix is verified, it sends a
"Resolved"/"Fixed" Pushover and closes its own tab with `agent-done` (dotfiles; logs to
`~/.local/state/scheduled-agents/done.log`; the conversation stays in `claude --resume`).

| Problem | Escalates after |
| --- | --- |
| A workflow's newest run on main or a v* tag failed (any jamespatedev repo, last 24 h) | at once |
| A self-hosted runner offline (windows-runner, mac-runner...) | 1 h |
| benchwarmer with no runner online for a repo | 30 min |
| A container restarting, unhealthy, or exited with an error under a restart policy (`ignore-containers` skips some) | 15 min |
| A disk's SMART error counters went up (reallocated, pending, uncorrectable, CRC, NVMe media errors) | at once (checked hourly) |

Guards: nothing within 20 minutes of codevm or the server booting, nothing while maintenance mode is on (`maint on
2h`, `maint off`, `maint` on codevm), nothing while the server is unreachable; one agent per problem per 6 hours; at
most 3 agents a day (then one Pushover); 5 or more failing containers at once are one Pushover, not agents.

State and a log: `~/.local/state/incidents/` on codevm. runner-watch (`scripts/runner-watch.sh`, on Unraid) is
separate: it alerts after 15 minutes even when codevm is down.
