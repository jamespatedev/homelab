#!/usr/bin/env bash
# vm-exec.sh '<powershell>' [timeout seconds]: runs PowerShell in the windows-runner VM through the QEMU guest agent
# (as SYSTEM), from any machine with SSH to the Unraid server, and prints its output. No network access to the VM
# needed. Example: scripts/vm-exec.sh 'Get-Service actions.runner.* | Format-List'
set -euo pipefail
cmd=$1; timeout=${2:-600}; vm=${VM:-windows-runner}
req=$(jq -nc --arg c "$cmd" '{execute:"guest-exec",arguments:{path:"powershell.exe",arg:["-NoProfile","-NonInteractive","-ExecutionPolicy","Bypass","-Command",$c],"capture-output":true}}')
pid=$(ssh root@homelab.home "virsh qemu-agent-command $vm $(printf %q "$req")" | jq -r .return.pid)
for ((i=0;i<timeout;i+=2)); do
  st=$(ssh root@homelab.home "virsh qemu-agent-command $vm '{\"execute\":\"guest-exec-status\",\"arguments\":{\"pid\":$pid}}'")
  if [ "$(jq -r .return.exited <<<"$st")" = true ]; then
    jq -r '.return["out-data"] // empty' <<<"$st" | base64 -d
    jq -r '.return["err-data"] // empty' <<<"$st" | base64 -d >&2
    exit "$(jq -r '.return.exitcode // 0' <<<"$st")"
  fi
  sleep 2
done
echo "timed out" >&2; exit 124
