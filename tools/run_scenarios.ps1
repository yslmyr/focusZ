<#
  tools/run_scenarios.ps1 - run every controlled scenario and print ONE
  assertion report (the reproducible evidence for a review round).

  Each scenario is executed by tools/_regctl.ps1, which asserts state changes
  and exits non-zero on any failure. This runner collects the ASSERT lines,
  writes the frames under tools/baseline/ and exits 1 when any scenario failed.

  Usage:
    pwsh -NoProfile -ExecutionPolicy Bypass -File .\tools\run_scenarios.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\run_scenarios.ps1 [-Only build,global-keys]

  Keep this file ASCII-only (FINDINGS #8).
#>
param(
  [string]$Only = '',
  [string]$OutDir = '',
  [int]$SettleMs = 1600
)
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
if ($OutDir -eq '') { $OutDir = Join-Path $PSScriptRoot 'baseline' }
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }

# scenario -> extra arguments for _regctl.ps1
$scenarios = [ordered]@{
  'smoke'         = @('-ResetFixture')
  'typing'        = @()
  'overlay'       = @()
  'overlay-mouse' = @()
  'build'         = @()
  'split'         = @()
  'fonts'         = @()
  'wheel'         = @('-Scroll','down')
  'palette-keys'  = @()
  'notify-stack'  = @()
  'global-keys'   = @()
  'cjk'           = @()
  'blur'          = @()
}
$want = @()
if ($Only -ne '') { $want = $Only.Split(',') | ForEach-Object { $_.Trim() } }
$rows = @()
$failed = 0
$totalOk = 0
$totalFail = 0
foreach ($s in $scenarios.Keys) {
  if ($want.Count -gt 0 -and ($want -notcontains $s)) { continue }
  $args = @("-Scenario", $s, "-OutFile", (Join-Path $OutDir ("ctl_" + ($s -replace "-", "_") + "_run.png")), "-SettleMs", $SettleMs)
  $args += $scenarios[$s]
  $out = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "_regctl.ps1") @args 2>&1 | Out-String
  $code = $LASTEXITCODE
  $ok = 0; $bad = 0
  foreach ($line in ($out -split "?
")) {
    if ($line -match '^ASSERT_OK') { $ok++ }
    if ($line -match '^ASSERT_FAIL') { $bad++; Write-Output ('    ' + $line) }
  }
  $totalOk += $ok
  $totalFail += $bad
  if ($code -ne 0) { $failed++ }
  Write-Output (("{0,-15} exit={1} assert_ok={2} assert_fail={3}" -f $s, $code, $ok, $bad))
}
Write-Output ('== scenarios: ' + $totalOk + ' ok / ' + $totalFail + ' failed assertions; failing scenarios: ' + $failed + ' ==')
if ($failed -gt 0 -or $totalFail -gt 0) { exit 1 }
exit 0
