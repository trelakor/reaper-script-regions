# Build the helper and put Script Regions into REAPER's Scripts folder.
# Then in REAPER: Actions > Show action list > New action > Load ReaScript,
# and pick "Script Regions.lua" from Scripts\Script Regions.
param([switch]$NoBuild)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
if (-not $NoBuild) {
    # Below-normal priority and half the cores, so the build only takes spare CPU.
    # stderr is merged inside cmd: Windows PowerShell treats a native program's
    # stderr as an error, and cargo reports progress there.
    # Run from the repo: cargo reads .cargo\config.toml (static C runtime) from
    # the current folder, not from --manifest-path.
    Push-Location $root
    try { cmd /c "start /b /belownormal /wait cargo build --release -j 8 2>&1" } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { throw "build failed" }
}
$dest = Join-Path $env:APPDATA 'REAPER\Scripts\Script Regions'
New-Item -ItemType Directory -Force $dest | Out-Null
Copy-Item (Join-Path $root 'reaper\Script Regions.lua') $dest -Force
Copy-Item (Join-Path $root 'target\release\script-regions.exe') $dest -Force
Write-Output "Installed to $dest"
