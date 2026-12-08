#!/usr/bin/env bash
# scripts/runners/mac.sh REPO: sets up the mac-runner Mac mini (macrunner.home) to build jamespatedev/REPO, from codevm.
# Installs REPO's build tools (Homebrew), installs a GitHub Actions runner for REPO in its own folder
# (~/actions-runner-REPO; winnow-desktop keeps ~/actions-runner), registers it (name mac-runner, labels self-hosted,
# macOS, ARM64) and runs it as a launchd LaunchAgent in the logged-in session (the iOS simulator needs it).
# Safe to re-run: installed tools are skipped, a registered runner isn't re-registered, the service is restarted so a
# changed PATH takes effect. A personal account's runners are per repo, hence one runner per repo per machine.
# The registration token goes to the Mac on stdin, never on a command line or in output.
set -euo pipefail
repo=${1:?usage: scripts/runners/mac.sh REPO}
host=${MAC_HOST:-macrunner.home}
owner=jamespatedev

case $repo in
  winnow-desktop | abyssal) ;;
  *) echo "mac.sh: no tool list for $repo; add one in the remote script's case" >&2; exit 2 ;;
esac

# The newest runner release and the SHA-256 its release notes publish for osx-arm64.
rel=$(gh api repos/actions/runner/releases/latest)
version=$(jq -r .tag_name <<<"$rel"); version=${version#v}
sha=$(jq -r .body <<<"$rel" | sed -n 's/.*BEGIN SHA osx-arm64 -->\([0-9a-f]\{64\}\)<.*/\1/p')
[ -n "$sha" ] || { echo "mac.sh: no osx-arm64 SHA in runner v$version's release notes" >&2; exit 1; }
token=$(gh api -X POST "repos/$owner/$repo/actions/runners/registration-token" -q .token)

remote() {
  set -euo pipefail
  local repo=$1 owner=$2 version=$3 sha=$4
  local brew=/opt/homebrew/bin/brew
  export PATH=/opt/homebrew/bin:/opt/homebrew/sbin:$PATH HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1
  formula() { for f in "$@"; do "$brew" list --formula "$f" >/dev/null 2>&1 || { echo "installing $f"; "$brew" install -q "$f"; }; done; }

  # Each repo's tools, and the PATH its runner gets (the runner reads .path when its service starts).
  local extra_path=""
  case $repo in
    winnow-desktop)
      # Flutter comes from subosito/flutter-action in each job; Xcode is installed by hand (App Store / xcodes).
      formula cocoapods exiftool ffmpeg jq
      ;;
    abyssal)
      # Tauri v2 + Go sidecar (go-sqlite3 needs cgo: Xcode's clang). Go 1.26, Node 22 + pnpm 12, Rust stable with the
      # Intel target too (universal release builds), aws CLI v2 (dev builds go to Cloudflare R2; credentials come from
      # repo secrets).
      formula go@1.26 node@22 rustup jq awscli
      local rustup; rustup="$("$brew" --prefix rustup)/bin/rustup"
      "$rustup" toolchain list | grep -q '^stable' || "$rustup" toolchain install stable --profile minimal
      "$rustup" default stable >/dev/null
      "$rustup" target list --installed | grep -q '^x86_64-apple-darwin$' || "$rustup" target add x86_64-apple-darwin
      local node_bin; node_bin="$("$brew" --prefix node@22)/bin"
      case "$(PATH="$node_bin:$PATH" pnpm --version 2>/dev/null || true)" in
        12.*) ;;
        *) echo "installing pnpm@12"; PATH="$node_bin:$PATH" npm install -g --silent pnpm@12 ;;
      esac
      extra_path="$node_bin:$("$brew" --prefix go@1.26)/bin:$("$brew" --prefix rustup)/bin:$HOME/.cargo/bin"
      ;;
  esac

  local dir=$HOME/actions-runner-$repo
  [ "$repo" = winnow-desktop ] && [ -d "$HOME/actions-runner" ] && dir=$HOME/actions-runner

  if [ ! -x "$dir/config.sh" ]; then
    echo "installing runner $version in $dir"
    mkdir -p "$dir"
    local tgz; tgz=$(mktemp)
    curl -fsSL -o "$tgz" "https://github.com/actions/runner/releases/download/v$version/actions-runner-osx-arm64-$version.tar.gz"
    echo "$sha  $tgz" | shasum -a 256 -c - >/dev/null
    tar -xzf "$tgz" -C "$dir"; rm -f "$tgz"
  fi
  cd "$dir"

  if [ -f .runner ] && grep -q "\"gitHubUrl\": \"https://github.com/$owner/$repo\"" .runner; then
    echo "runner already registered to $owner/$repo"
  else
    [ -n "${RUNNER_TOKEN:-}" ] || { echo "no registration token" >&2; return 1; }
    ./config.sh --unattended --url "https://github.com/$owner/$repo" --token "$RUNNER_TOKEN" \
      --name mac-runner --work _work --replace >/dev/null
    echo "registered runner mac-runner to $owner/$repo"
  fi

  # Restart only when the PATH changed or the service isn't running: a restart kills a job in progress.
  local want="${extra_path:+$extra_path:}/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  local restart=no
  if [ "$(cat .path 2>/dev/null)" != "$want" ]; then printf '%s\n' "$want" > .path; restart=yes; fi
  if ! ls "$HOME/Library/LaunchAgents/actions.runner.$owner-$repo."*.plist >/dev/null 2>&1; then
    ./svc.sh install >/dev/null
    restart=yes
  fi
  ./svc.sh status 2>/dev/null | grep -q -i 'started' || restart=yes
  if [ "$restart" = yes ]; then
    ./svc.sh stop >/dev/null 2>&1 || true
    ./svc.sh start >/dev/null
    echo "service (re)started"
  fi
  ./svc.sh status | grep -i -m1 'started' || { echo "service not running" >&2; return 1; }
}

{
  printf 'RUNNER_TOKEN=%q\n' "$token"
  declare -f remote
  printf 'remote %q %q %q %q\n' "$repo" "$owner" "$version" "$sha"
} | ssh -o BatchMode=yes "$host" 'bash -s'
