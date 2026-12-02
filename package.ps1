# Build the file to share: dist\Install-Script-Regions.exe. It's the helper
# itself; double-clicked, it installs the action into REAPER.
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
# Below-normal priority and half the cores, so the build only takes spare CPU.
# stderr is merged inside cmd: Windows PowerShell treats a native program's
# stderr as an error, and cargo reports progress there.
# Run from the repo: cargo reads .cargo\config.toml (static C runtime) from
# the current folder, not from --manifest-path.
Push-Location $root
try { cmd /c "start /b /belownormal /wait cargo build --release -j 8 2>&1" } finally { Pop-Location }
if ($LASTEXITCODE -ne 0) { throw "build failed" }
$dist = Join-Path $root 'dist'
New-Item -ItemType Directory -Force $dist | Out-Null
$out = Join-Path $dist 'Install-Script-Regions.exe'
Copy-Item (Join-Path $root 'target\release\script-regions.exe') $out -Force
Write-Output "Built $out"
