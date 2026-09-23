<#
  tools/check_layers.ps1 - layering hard checks + metrics (plan A7/A8)

  Hard check A (window/system API): a Win32 *call* - "w.<fn>(" - may only appear in
    src/c.zig, src/platform/**.zig, and the explicit whitelist.
    Constant and type references (w.WM_PAINT, w.RECT, w.WPARAM, w.HWND ...) are exempt:
    they are data/layout, not behavior, and focus's own platform files use them directly.
  Hard check B (graphics API): a "gdip.<fn>(" call may only appear in src/c.zig,
    src/platform/**.zig, src/render*.zig and the whitelist. The GDI+/D2D/DWrite bindings
    ARE the renderer backend's implementation detail (plan §4.4 keeps them there).
  Hard check C: files under src/{platform,input,widgets,render} must not import upward.

  Whitelist: EMPTY from the end of P4 on - palette.zig and notify.zig now call the
             platform layer like everything else, so nothing may hide behind it.
  Test scaffold (P5): src/test_render.zig builds its own offscreen DCs and reads the
             pixels back, so it is a boundary file next to src/render* - the pixel
             suite is what proves the backends, and it needs the raw objects.
  Metrics:   per-file line counts, main.zig lines, whitelist hit counts (curve only).

  Usage:
    .\tools\check_layers.ps1              # strict: exit 1 when a hard check fails
    .\tools\check_layers.ps1 -Baseline    # baseline mode: report only, exit 0

  Keep this file ASCII-only (see tools/baseline/FINDINGS.md #8).
#>
param(
  [switch]$Baseline,
  [string]$Whitelist = '',
  [string]$SrcDir = ''
)
$ErrorActionPreference = 'Continue'
if ($SrcDir -eq '') { $SrcDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'src' }
$srcRoot = Split-Path $SrcDir -Parent
$wl = @()
if ($Whitelist -ne '') { $wl = $Whitelist.Split(',') | ForEach-Object { $_.Trim() } }

function Get-CodeText([string]$path) {
  # strip line comments before matching: "w.Foo(" inside a comment is not a dependency
  $raw = Get-Content -Raw -LiteralPath $path
  $out = New-Object System.Text.StringBuilder
  foreach ($line in ($raw -split "`n")) {
    [void]$out.AppendLine(($line -replace '//.*$', ''))
  }
  return $out.ToString()
}

$rxCall = [regex]'\b(w|gdip)\.([A-Za-z_][A-Za-z0-9_]*)\s*\('
$files = Get-ChildItem -Path $SrcDir -Recurse -File -Filter '*.zig' | Sort-Object FullName
$allowedHits = @{}
$violA = @{}
$violB = @{}
foreach ($f in $files) {
  $rel = ($f.FullName.Substring($srcRoot.Length + 1)) -replace '\\', '/'
  $code = Get-CodeText $f.FullName
  $nw = 0
  $ng = 0
  foreach ($m in $rxCall.Matches($code)) {
    if ($m.Groups[1].Value -eq 'w') { $nw++ } else { $ng++ }
  }
  if (($nw + $ng) -eq 0) { continue }
  # Core boundaries: raw declarations (c.zig), the platform layer, the file-system
  # boundary (file_io.zig - plan 4.1 keeps it) and the process/pipe boundary
  # (build_system.zig, focus build_system_windows.jai's counterpart; renamed 8a84a8b).
  # P5: the render-test scaffold (offscreen DCs + pixel readback) is a boundary too.
  $isCore = ($rel -eq 'src/c.zig') -or ($rel -like 'src/platform/*') -or
            ($rel -eq 'src/file_io.zig') -or ($rel -eq 'src/build_system.zig') -or
            ($rel -eq 'src/test_render.zig')
  $isWhitelisted = $wl -contains $f.Name
  $isRenderBackend = ($rel -like 'src/render*')
  if ($isCore) {
    $allowedHits[$rel] = "w=$nw gdip=$ng"
  } elseif ($isWhitelisted) {
    $allowedHits[($rel + ' (whitelist)')] = "w=$nw gdip=$ng"
  } else {
    if ($nw -gt 0) { $violA[$rel] = $nw }
    if ($ng -gt 0 -and -not $isRenderBackend) { $violB[$rel] = $ng }
  }
}

Write-Output '== check_layers =='
Write-Output '[hard-A] Win32 call sites (w.<fn>)'
Write-Output ('  allowed: ' + (($allowedHits.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '))
$aTotal = ($violA.Values | Measure-Object -Sum).Sum
if ($null -eq $aTotal) { $aTotal = 0 }
Write-Output ('  violations: ' + $violA.Count + ' file(s), ' + $aTotal + ' call(s)')
foreach ($k in ($violA.GetEnumerator() | Sort-Object Value -Descending)) { Write-Output ('    ' + $k.Key + '=' + $k.Value) }

Write-Output '[hard-B] graphics calls (gdip.<fn>) outside c.zig/platform/render*'
$bTotal = ($violB.Values | Measure-Object -Sum).Sum
if ($null -eq $bTotal) { $bTotal = 0 }
Write-Output ('  violations: ' + $violB.Count + ' file(s), ' + $bTotal + ' call(s)')
foreach ($k in ($violB.GetEnumerator() | Sort-Object Value -Descending)) { Write-Output ('    ' + $k.Key + '=' + $k.Value) }

$upRules = @{}
$upRules['platform'] = @('app.zig','paint.zig','draw.zig','widgets/','input/','render.zig','render/','overlay.zig','palette.zig','notify.zig','keymap.zig','editor_manager.zig')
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
Write-Output '[hard-C] upward imports'
if ($upViolations.Count -eq 0) { Write-Output '  none' } else { $upViolations | ForEach-Object { Write-Output ('  ' + $_) } }

Write-Output '[metrics] line counts (no thresholds)'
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

$hardFail = ($violA.Count -gt 0) -or ($violB.Count -gt 0) -or ($upViolations.Count -gt 0)
if ($hardFail -and -not $Baseline) { Write-Output 'RESULT: FAIL (see above)'; exit 1 }
if ($hardFail) { Write-Output 'RESULT: baseline recorded (violations expected until P4)' } else { Write-Output 'RESULT: PASS' }
exit 0
