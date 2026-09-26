<#
  tools/make-installer.ps1 - build the focusZ Windows installer.

  Prereqs: zig build (fresh zig-out\bin\focusZ.exe) and Inno Setup 6
  (winget install -e --id JRSoftware.InnoSetup).

  Usage:
    pwsh -NoProfile -ExecutionPolicy Bypass -File .\tools\make-installer.ps1 [-Version 1.0.0]

  Output: installer\focusZ-<version>-setup.exe
#>
param([string]$Version = '1.0.0')
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Set-Location $root

# winget installs per-user (LOCALAPPDATA) or per-machine (Program Files).
$iscc = @(
  "$env:ProgramFiles(x86)\Inno Setup 6\ISCC.exe",
  "$env:ProgramFiles\Inno Setup 6\ISCC.exe",
  "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $iscc) { Write-Error 'Inno Setup 6 not found (winget install -e --id JRSoftware.InnoSetup)'; exit 1 }

if (-not (Test-Path 'zig-out\bin\focusZ.exe')) { Write-Error 'zig-out\bin\focusZ.exe missing - run zig build first'; exit 1 }

New-Item -ItemType Directory -Force -Path 'installer' | Out-Null
& $iscc "/DVersion=$Version" 'installer\focusz.iss' | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Error "ISCC failed ($LASTEXITCODE)"; exit $LASTEXITCODE }

$out = "installer\focusZ-$Version-setup.exe"
Write-Output ("installer: " + (Join-Path $root $out) + " (" + [math]::Round((Get-Item $out).Length / 1MB, 1) + " MB)")
