<#
  tools/check_layers.ps1 - layering hard checks + metrics (plan A7/A8)

  Hard check 1: raw Win32 access (the "w." or "gdip." prefix) may only appear in
                src/c.zig, src/platform/**.zig, and the explicit whitelist.
                (P1 whitelist = palette.zig, notify.zig; it must be empty by the end of P4.)
  Hard check 2: files under src/{platform,input,widgets,render} must not import upward
                (platform -> nothing above it; render -> not paint/widgets/app).
  Metrics:      per-file line counts, main.zig lines, whitelist hit counts
                (recorded only - no thresholds, they are a progress curve).

  Usage:
    .\tools\check_layers.ps1              # strict: exit 1 when a hard check fails
    .\tools\check_layers.ps1 -Baseline    # baseline mode: report only, exit 0

  Keep this file ASCII-only: Windows PowerShell 5.1 decodes BOM-less UTF-8 as ANSI/GBK
  and mojibake in comments can break parsing (see tools/baseline/FINDINGS.md #8).
#>
param(
  [switch]$Baseline,
  [string]$Whitelist = 'palette.zig,notify.zig',
  [string]$SrcDir = ''
)
$ErrorActionPreference = 'Continue'
if ($SrcDir -eq '') { $SrcDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'src' }
$srcRoot = Split-Path $SrcDir -Parent
$wl = @()
if ($Whitelist -ne '') { $wl = $Whitelist.Split(',') | ForEach-Object { $_.Trim() } }

function Get-CodeText([string]$path) {
  # strip line comments before prefix matching: "w." inside a comment is not a dependency
  $raw = Get-Content -Raw -LiteralPath $path
  $out = New-Object System.Text.StringBuilder
  foreach ($line in ($raw -split "`n")) {
    [void]$out.AppendLine(($line -replace '//.*$', ''))
  }
  return $out.ToString()
}

$files = Get-ChildItem -Path $SrcDir -Recurse -File -Filter '*.zig' | Sort-Object FullName
$allowedHits = @{}
$violations = @{}
foreach ($f in $files) {
  $rel = ($f.FullName.Substring($srcRoot.Length + 1)) -replace '\\', '/'
  $code = Get-CodeText $f.FullName
  $n = ([regex]::Matches($code, '\b(w|gdip)\.')).Count
  if ($n -eq 0) { continue }
  $isPlatform = ($rel -eq 'src/c.zig') -or ($rel -like 'src/platform/*')
  $isWhitelisted = $wl -contains $f.Name
  if ($isPlatform) { $allowedHits[$rel] = $n }
  elseif ($isWhitelisted) { $allowedHits[($rel + ' (whitelist)')] = $n }
  else { $violations[$rel] = $n }
}

Write-Output '== check_layers =='
Write-Output '[hard-1] raw Win32 (w./gdip.) prefixes'
Write-Output ('  allowed: ' + (($allowedHits.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '))
$vTotal = ($violations.Values | Measure-Object -Sum).Sum
if ($null -eq $vTotal) { $vTotal = 0 }
Write-Output ('  violations: ' + $violations.Count + ' file(s), ' + $vTotal + ' hit(s)')
foreach ($k in ($violations.GetEnumerator() | Sort-Object Value -Descending)) {
  Write-Output ('    ' + $k.Key + '=' + $k.Value)
}

$upRules = @{}
$upRules['platform'] = @('app.zig','paint.zig','draw.zig','widgets/','input/','render/','overlay.zig','palette.zig','notify.zig','keymap.zig','editor_manager.zig')
$upRules['input']    = @('app.zig','paint.zig','draw.zig','widgets/','overlay.zig','palette.zig','notify.zig')
$upRules['render']   = @('app.zig','paint.zig','draw.zig','widgets/','overlay.zig','palette.zig','notify.zig')
$upRules['widgets']  = @()
$upViolations = @()
foreach ($dir in $upRules.Keys) {
  $d = Join-Path $SrcDir $dir
  if (-not (Test-Path $d)) { continue }
  foreach ($f in (Get-ChildItem -Path $d -Recurse -File -Filter '*.zig')) {
    $t = Get-Content -Raw -LiteralPath $f.FullName
    foreach ($m in [regex]::Matches($t, '@import\("([^"]+)"\)')) {
      $imp = $m.Groups[1].Value
      foreach ($bad in $upRules[$dir]) {
        if ($imp -like "*$bad*") { $upViolations += ("$($f.Name) -> $imp (rule: $dir)") }
      }
    }
  }
}
Write-Output '[hard-2] upward imports'
if ($upViolations.Count -eq 0) { Write-Output '  none' } else { $upViolations | ForEach-Object { Write-Output ('  ' + $_) } }

Write-Output '[metrics] line counts (no thresholds, recorded for the curve)'
$lines = @{}
foreach ($f in $files) {
  $n = (Get-Content -LiteralPath $f.FullName | Measure-Object -Line).Lines
  $rel = ($f.FullName.Substring($srcRoot.Length + 1)) -replace '\\', '/'
  $lines[$rel] = $n
}
$top = $lines.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 8
Write-Output ('  top: ' + (($top | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '))
$mainLines = (Get-Content (Join-Path $SrcDir 'main.zig') | Measure-Object -Line).Lines
$total = ($lines.Values | Measure-Object -Sum).Sum
Write-Output ("  main.zig=$mainLines  files=$($files.Count)  total=$total")

$hardFail = ($violations.Count -gt 0) -or ($upViolations.Count -gt 0)
if ($hardFail -and -not $Baseline) {
  Write-Output 'RESULT: FAIL (see above)'
  exit 1
}
if ($hardFail) { Write-Output 'RESULT: baseline recorded (violations expected until P4)' }
else { Write-Output 'RESULT: PASS' }
exit 0
