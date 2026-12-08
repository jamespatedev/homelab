# Runs inside the windows-runner VM as SYSTEM (sent by scripts/runners/windows.sh through vm-exec.sh). Installs the
# repo's build tools under C:\tools, installs a GitHub Actions runner in its own folder, registers it and runs it as
# a service under .\runner. Safe to re-run. Prints no secrets.
param(
  [string]$Repo, [string]$Owner, [string]$Version, [string]$RunnerSha, [string]$Token, [string]$Password,
  [string]$GoVersion, [string]$GoSha, [string]$NodeVersion, [string]$NodeSha, [string]$MingwUrl, [string]$MingwSha
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'
$tools = 'C:\tools'
New-Item -ItemType Directory -Force $tools | Out-Null

# Runs a native program; under ErrorActionPreference=Stop, PowerShell 5 turns its stderr lines into terminating
# errors, so judge it by exit code instead.
function Invoke-Native([string]$What, [scriptblock]$Cmd) {
  $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { & $Cmd 2>&1 | Out-Null } finally { $ErrorActionPreference = $old }
  if ($LASTEXITCODE) { throw "$What failed (exit $LASTEXITCODE)" }
}
function Get-Verified([string]$Url, [string]$Sha, [string]$Out) {
  Invoke-WebRequest $Url -OutFile $Out -UseBasicParsing
  $h = (Get-FileHash $Out -Algorithm SHA256).Hash.ToLower()
  if ($h -ne $Sha.ToLower()) { Remove-Item $Out -Force; throw "checksum mismatch: $Url" }
}
# Unzips an archive whose content is one top folder, and puts that folder at $Dest (replacing it).
function Expand-Into([string]$Zip, [string]$Dest) {
  $tmp = Join-Path $env:TEMP ([guid]::NewGuid())
  Expand-Archive $Zip $tmp
  $inner = @(Get-ChildItem $tmp)
  $src = if ($inner.Count -eq 1 -and $inner[0].PSIsContainer) { $inner[0].FullName } else { $tmp }
  if (Test-Path $Dest) { Remove-Item $Dest -Recurse -Force }
  Move-Item $src $Dest
  if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
  Remove-Item $Zip -Force
}

# Each repo's tools. They go on that repo's runner PATH only (.path), not the machine PATH, so one repo's toolchain
# (MinGW's gcc, say) can't change another's build (winnow's Flutter/MSVC).
$extraPath = @()
$extraEnv = @()
switch ($Repo) {
  'winnow-desktop' {
    # Visual Studio Build Tools (C++), Git and 7-Zip are installed by hand; Flutter comes from flutter-action per job.
  }
  'abyssal' {
    # Tauri v2 (Rust, MSVC toolchain; WebView2 ships with Windows 11) + a Go sidecar using go-sqlite3: cgo needs gcc,
    # hence MinGW-w64. Node 22 + pnpm 12 for the frontend. aws CLI v2 (machine-wide installer) for dev builds to
    # Cloudflare R2; credentials come from repo secrets. `shell: bash` uses Git for Windows' bash, which puts its own
    # usr/bin (sed, cp) on PATH.
    $goDir = "$tools\go1.26"
    if (-not (Test-Path "$goDir\bin\go.exe") -or ((& "$goDir\bin\go.exe" version) -notmatch "go$([regex]::Escape($GoVersion)) ")) {
      Get-Verified "https://go.dev/dl/go$GoVersion.windows-amd64.zip" $GoSha "$env:TEMP\go.zip"
      Expand-Into "$env:TEMP\go.zip" $goDir
      "installed Go $GoVersion"
    }
    $nodeDir = "$tools\node22"
    if (-not (Test-Path "$nodeDir\node.exe") -or ((& "$nodeDir\node.exe" --version) -ne "v$NodeVersion")) {
      Get-Verified "https://nodejs.org/dist/v$NodeVersion/node-v$NodeVersion-win-x64.zip" $NodeSha "$env:TEMP\node.zip"
      Expand-Into "$env:TEMP\node.zip" $nodeDir
      "installed Node $NodeVersion"
    }
    $pv = if (Test-Path "$nodeDir\pnpm.cmd") { (& "$nodeDir\pnpm.cmd" --version) } else { '' }
    if ($pv -notmatch '^12\.') {
      $env:Path = "$nodeDir;$env:Path"
      Invoke-Native 'npm install pnpm@12' { & "$nodeDir\npm.cmd" install -g --prefix $nodeDir --silent pnpm@12 }
      "installed pnpm $(& "$nodeDir\pnpm.cmd" --version)"
    }
    if (-not (Test-Path 'C:\Program Files\Amazon\AWSCLIV2\aws.exe')) {
      $msi = "$env:TEMP\AWSCLIV2.msi"
      Invoke-WebRequest 'https://awscli.amazonaws.com/AWSCLIV2.msi' -OutFile $msi -UseBasicParsing
      $sig = Get-AuthenticodeSignature $msi
      if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Amazon') { Remove-Item $msi -Force; throw 'AWSCLIV2.msi signature check failed' }
      Invoke-Native 'aws CLI install' { & msiexec.exe /i $msi /qn /norestart | Out-Null; $global:LASTEXITCODE = $LASTEXITCODE }
      Remove-Item $msi -Force
      "installed aws CLI"
    }
    $mingw = "$tools\mingw64"
    if (-not (Test-Path "$mingw\bin\gcc.exe")) {
      Get-Verified $MingwUrl $MingwSha "$env:TEMP\mingw.zip"
      Expand-Into "$env:TEMP\mingw.zip" $mingw
      "installed MinGW-w64 gcc"
    }
    $env:RUSTUP_HOME = "$tools\rustup"; $env:CARGO_HOME = "$tools\cargo"
    $rustup = "$tools\cargo\bin\rustup.exe"
    if (-not (Test-Path $rustup)) {
      $base = 'https://static.rust-lang.org/rustup/dist/x86_64-pc-windows-msvc/rustup-init.exe'
      Invoke-WebRequest "$base.sha256" -OutFile "$env:TEMP\rustup-init.sha256" -UseBasicParsing
      $sha = ((Get-Content "$env:TEMP\rustup-init.sha256" -Raw).Trim() -split '\s+')[0]
      Remove-Item "$env:TEMP\rustup-init.sha256" -Force
      Get-Verified $base $sha "$env:TEMP\rustup-init.exe"
      Invoke-Native 'rustup-init' { & "$env:TEMP\rustup-init.exe" -y --no-modify-path --profile minimal --default-toolchain stable-x86_64-pc-windows-msvc }
      Remove-Item "$env:TEMP\rustup-init.exe" -Force
    }
    # Also finishes an interrupted install.
    if (-not ((& $rustup toolchain list) -match '^stable-x86_64-pc-windows-msvc')) {
      Invoke-Native 'rustup toolchain install' { & $rustup toolchain install stable-x86_64-pc-windows-msvc --profile minimal }
    }
    Invoke-Native 'rustup default' { & $rustup default stable-x86_64-pc-windows-msvc }
    "Rust: $((& "$tools\cargo\bin\rustc.exe" --version))"
    $extraPath = @($nodeDir, "$goDir\bin", "$tools\cargo\bin", "$mingw\bin")
    $extraEnv = @("RUSTUP_HOME=$tools\rustup", "CARGO_HOME=$tools\cargo")
  }
  default { throw "no tool list for $Repo" }
}
# The runner account writes Cargo's registry, rustup toolchains and so on; new files inherit this.
Invoke-Native 'icacls' { & icacls $tools /grant 'runner:(OI)(CI)M' /Q }

$dir = if ($Repo -eq 'winnow-desktop' -and (Test-Path 'C:\actions-runner\config.cmd')) { 'C:\actions-runner' } else { "C:\actions-runner-$Repo" }
if (-not (Test-Path "$dir\config.cmd")) {
  New-Item -ItemType Directory -Force $dir | Out-Null
  Get-Verified "https://github.com/actions/runner/releases/download/v$Version/actions-runner-win-x64-$Version.zip" $RunnerSha "$env:TEMP\runner.zip"
  Expand-Archive "$env:TEMP\runner.zip" $dir -Force
  Remove-Item "$env:TEMP\runner.zip" -Force
  "installed runner $Version in $dir"
}
Set-Location $dir

$registered = $false
if (Test-Path .runner) {
  $url = (Get-Content .runner -Raw | ConvertFrom-Json).gitHubUrl
  $registered = $url -in @("https://github.com/$Owner/$Repo")
}
if ($registered) {
  "runner already registered to $Owner/$Repo"
} else {
  if (-not $Token -or -not $Password) { throw 'registration needs a token and the .\runner password' }
  Invoke-Native "config.cmd (see $dir\_diag)" { & .\config.cmd --unattended --url "https://github.com/$Owner/$Repo" --token $Token `
    --name windows-runner --work _work --replace --runasservice --windowslogonaccount '.\runner' --windowslogonpassword $Password }
  "registered runner windows-runner to $Owner/$Repo"
}

# The job's PATH and env. On Windows the runner service doesn't apply .path (that's runsvc.sh, Linux/macOS), so they
# go in the service's own environment (registry Environment, REG_MULTI_SZ), which Windows gives the service process
# and so every job. Restart only when it changed or the service isn't running: a restart kills a job in progress.
$svc = Get-Service "actions.runner.$Owner-$Repo.*" -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $svc) { throw "no service actions.runner.$Owner-$Repo.* after registration" }
$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$want = @("PATH=" + ((@($extraPath) + @($machinePath)) -join ';')) + @($extraEnv)
$key = "HKLM:\SYSTEM\CurrentControlSet\Services\$($svc.Name)"
$have = @((Get-ItemProperty $key -Name Environment -ErrorAction SilentlyContinue).Environment)
$restart = $false
if (($have -join "`n") -ne ($want -join "`n")) {
  New-ItemProperty $key -Name Environment -PropertyType MultiString -Value $want -Force | Out-Null
  $restart = $true
}
if ($svc.Status -ne 'Running') { $restart = $true }
if ($restart) { Restart-Service $svc.Name -Force; "service $($svc.Name) (re)started" }
"service $($svc.Name): $((Get-Service $svc.Name).Status)"
