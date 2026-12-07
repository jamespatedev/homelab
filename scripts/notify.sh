#!/usr/bin/env bash
# notify.sh "<title>" < message: sends a Pushover notification through the Unraid server, where the Pushover keys
# live (/mnt/user/appdata/env/.env, read there; they never reach this machine). Works from any machine with SSH to
# the server. Example: echo "Disk 3 reallocated sectors went up" | scripts/notify.sh "Homelab updates"
set -euo pipefail
title=${1:?usage: notify.sh "<title>" < message}
ssh root@homelab.home "title=$(printf %q "$title")"'
  env=/mnt/user/appdata/env/.env
  token=$(grep "^PUSHOVER_TOKEN=" "$env" | cut -d= -f2-)
  user=$(grep "^PUSHOVER_USER=" "$env" | cut -d= -f2-)
  curl -sf -o /dev/null --form-string "token=$token" --form-string "user=$user" \
    --form-string "title=$title" --form-string "message=$(cat)" \
    https://api.pushover.net/1/messages.json'
