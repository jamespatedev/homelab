#!/usr/bin/env bash
# scripts/runners/windows.sh REPO: sets up the windows-runner VM to build jamespatedev/REPO, from codevm.
# Installs REPO's build tools under C:\tools, installs a GitHub Actions runner for REPO in its own folder
# (C:\actions-runner-REPO; winnow-desktop keeps C:\actions-runner), registers it (name windows-runner, labels
# self-hosted, Windows, X64) and runs it as a service under .\runner. The work is windows-setup.ps1, run through
# scripts/vm-exec.sh (QEMU guest agent, as SYSTEM). Safe to re-run.
# The .\runner password is WINDOWS_RUNNER_PASSWORD in the server's .env; it and the registration token are read into
# variables and sent inside the encoded payload, never printed or put on this machine's command lines.
set -euo pipefail
repo=${1:?usage: scripts/runners/windows.sh REPO}
here=$(cd "$(dirname "$0")" && pwd)
owner=jamespatedev
ps1() { printf "'%s'" "${1//\'/\'\'}"; }   # a PowerShell single-quoted string

rel=$(gh api repos/actions/runner/releases/latest)
version=$(jq -r .tag_name <<<"$rel"); version=${version#v}
runner_sha=$(jq -r .body <<<"$rel" | sed -n 's/.*BEGIN SHA win-x64 -->\([0-9a-f]\{64\}\)<.*/\1/p')
[ -n "$runner_sha" ] || { echo "windows.sh: no win-x64 SHA in runner v$version's release notes" >&2; exit 1; }

go_version="" go_sha="" node_version="" node_sha="" mingw_url="" mingw_sha=""
if [ "$repo" = abyssal ]; then
  go=$(curl -fsSL 'https://go.dev/dl/?mode=json&include=all' | jq -c '[.[] | select(.stable and (.version | startswith("go1.26.")))][0].files[] | select(.os == "windows" and .arch == "amd64" and .kind == "archive")')
  go_version=$(jq -r '.version | ltrimstr("go")' <<<"$go"); go_sha=$(jq -r .sha256 <<<"$go")
  node_version=$(curl -fsSL https://nodejs.org/dist/index.json | jq -r '[.[] | select(.version | startswith("v22."))][0].version | ltrimstr("v")')
  node_sha=$(curl -fsSL "https://nodejs.org/dist/v$node_version/SHASUMS256.txt" | awk -v f="node-v$node_version-win-x64.zip" '$2 == f {print $1}')
  mw=$(gh api repos/brechtsanders/winlibs_mingw/releases/latest)
  mingw_url=$(jq -r '[.assets[] | select(.name | test("^winlibs-x86_64-posix-seh-gcc-.*-mingw-w64ucrt-.*\\.zip$"))][0].browser_download_url' <<<"$mw")
  mingw_sha=$(curl -fsSL "$mingw_url.sha256" | grep -o -m1 '[0-9a-f]\{64\}')
  for v in go_sha node_sha mingw_sha; do [ -n "${!v}" ] || { echo "windows.sh: couldn't resolve $v" >&2; exit 1; }; done
fi

token=$(gh api -X POST "repos/$owner/$repo/actions/runners/registration-token" -q .token)
password=$(ssh -o BatchMode=yes homelab.home 'v=$(grep -m1 "^WINDOWS_RUNNER_PASSWORD=" /mnt/user/appdata/env/.env | cut -d= -f2-); printf "%s" "$v"')
password=${password#\'}; password=${password%\'}; password=${password#\"}; password=${password%\"}
[ -n "$password" ] || { echo "windows.sh: add WINDOWS_RUNNER_PASSWORD='...' (the .\\runner account's password) to /mnt/user/appdata/env/.env on the server" >&2; exit 1; }

# The body goes in a PowerShell here-string, which a line starting with '@ would end early (and could make the
# line holding the secrets show up in a parse error), so refuse that. Errors print only their message and line.
body=$(cat "$here/windows-setup.ps1")
if grep -q "^'@" <<<"$body"; then echo "windows.sh: windows-setup.ps1 has a line starting with '@" >&2; exit 1; fi
call="try {
\$p = @{ Repo=$(ps1 "$repo"); Owner=$(ps1 "$owner"); Version=$(ps1 "$version"); RunnerSha=$(ps1 "$runner_sha"); Token=$(ps1 "$token"); Password=$(ps1 "$password"); GoVersion=$(ps1 "$go_version"); GoSha=$(ps1 "$go_sha"); NodeVersion=$(ps1 "$node_version"); NodeSha=$(ps1 "$node_sha"); MingwUrl=$(ps1 "$mingw_url"); MingwSha=$(ps1 "$mingw_sha") }
\$sb = [scriptblock]::Create(@'
$body
'@)
& \$sb @p
} catch { 'ERROR: ' + \$_.Exception.Message.Split([char]10)[0] + ' (setup line ' + \$_.InvocationInfo.ScriptLineNumber + ')'; exit 1 }"
b64=$(printf '%s' "$call" | base64 -w0)
unset token password call
"$here/../vm-exec.sh" "try { & ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$b64')))) } catch { 'ERROR: ' + \$_.Exception.Message.Split([char]10)[0]; exit 1 }" 1800
