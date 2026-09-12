# Repro: double-click word selection (user report "双击选中单词失效了").
# Drives the app exactly like the OS would for a double click:
#   WM_MOUSEMOVE, WM_LBUTTONDOWN(1), WM_LBUTTONUP, <dblclick time>,
#   WM_LBUTTONDBLCLK(2), WM_LBUTTONUP - via SendMessageW (ClickAt semantics).
# Asserts from the app-rendered frame (FOCUSZ_FRAME_DUMP): a word selection
# paints a solid selection rectangle over the first word, which shows up as a
# large ink delta in the first text row band.
#
#   .\tools\repro_dblclick.ps1 -Mode msg     # message-level double click
#   .\tools\repro_dblclick.ps1 -Mode real    # SendInput real double click
param(
  [ValidateSet('msg','real')][string]$Mode = 'msg',
  [string]$FirstLine = 'alpha bravo charlie delta',
  [int]$WinW = 1200,
  [int]$WinH = 800
)
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Drawing
if (-not ('Drv' -as [type])) {
  Add-Type -TypeDefinition (Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '_drive_cs.cs'))
}
if (-not ('Ctl' -as [type])) {
Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class Ctl {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  public static IntPtr Found = IntPtr.Zero;
  public static string Need = "";
  public static bool Cb(IntPtr h, IntPtr l) {
    if (!IsWindowVisible(h)) return true;
    var sb = new StringBuilder(256); GetClassNameW(h, sb, 256);
    if (sb.ToString() == Need && Found == IntPtr.Zero) { Found = h; return false; }
    return true;
  }
  public static IntPtr FindCls(string cls) { Need = cls; Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero); return Found; }
}
"@
}
$root = Split-Path $PSScriptRoot -Parent
$workDir = Join-Path $root 'tools'
Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 300

$env:FOCUSZ_TRACE = Join-Path $PSScriptRoot 'trace.txt'
Remove-Item $env:FOCUSZ_TRACE -ErrorAction SilentlyContinue
$env:FOCUSZ_TEST_INPUT = '1'
# GDI+ backend: this desktop occasionally tears down the D2D device chain
# ("d2d device lost" in the trace), and then the frame dump comes back black.
# The double-click chain under test is backend-independent.
$env:FOCUSZ_BACKEND = 'gdip'
$env:FOCUSZ_FRAME_DUMP = Join-Path $PSScriptRoot 'frame.raw'
Remove-Item $env:FOCUSZ_FRAME_DUMP -ErrorAction SilentlyContinue
Remove-Item ($env:FOCUSZ_FRAME_DUMP + '.size') -ErrorAction SilentlyContinue

$fixture = Join-Path $workDir '_t2.txt'
Set-Content -LiteralPath $fixture -Value ($FirstLine + "`n" + ("filler line fills the row width nicely`n" * 200)) -Encoding utf8

$proc = Start-Process -FilePath (Join-Path $root 'zig-out\bin\focusZ.exe') -ArgumentList '_t2.txt' -WorkingDirectory $workDir -PassThru
$script:hw = [IntPtr]::Zero
for ($i = 0; $i -lt 60; $i++) {
  Start-Sleep -Milliseconds 200
  $script:hw = [Ctl]::FindCls('FocusedEditorZig')
  if ($script:hw -ne [IntPtr]::Zero) { break }
}
if ($script:hw -eq [IntPtr]::Zero) { Write-Output 'FAIL no window'; exit 1 }
Start-Sleep -Milliseconds 1200

function Read-Frame {
  $raw = $env:FOCUSZ_FRAME_DUMP
  for ($i = 0; $i -lt 30; $i++) {
    [void][Drv]::Poke($script:hw)
    Start-Sleep -Milliseconds 120
    if ((Test-Path ($raw + '.size')) -and (Test-Path $raw)) {
      $wh = (Get-Content -Raw ($raw + '.size')).Trim().Split('x')
      $script:capW = [int]$wh[0]; $script:capH = [int]$wh[1]
      $bytes = [System.IO.File]::ReadAllBytes($raw)
      if ($bytes.Length -eq ($script:capW * $script:capH * 4)) { return ,$bytes }
    }
  }
  return $null
}
function Save-Bits([byte[]]$bits, [string]$path) {
  $bmp = New-Object System.Drawing.Bitmap($script:capW, $script:capH, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $rect = New-Object System.Drawing.Rectangle(0, 0, $script:capW, $script:capH)
  $data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::WriteOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  [System.Runtime.InteropServices.Marshal]::Copy($bits, 0, $data.Scan0, $bits.Length)
  $bmp.UnlockBits($data)
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  Write-Output ("SHOT " + $path + " " + $script:capW + "x" + $script:capH)
}

$before = Read-Frame
if ($null -eq $before) { Write-Output 'FAIL no frame'; Stop-Process -Id $proc.Id -Force; exit 1 }
Save-Bits $before (Join-Path $PSScriptRoot 'r_dbl_before.png')

# First text row band from the trace's last full pane draw.
$lh = 20.0
foreach ($line in ((Get-Content $env:FOCUSZ_TRACE -Raw -ErrorAction SilentlyContinue) -split '\r?\n')) {
  if ($line -match 'pane draw .*band=full pane_h=[0-9.]+ lh=([0-9.]+)') { $lh = [double]$Matches[1] }
}
Write-Output ("NOTE lh=" + $lh)

# Find the first WORD on row 0: per-column ink scan over the row band, then
# group inked columns into words separated by gaps wider than 12px (the
# inter-LETTER gaps of a 33px monospace glyph are ~5-8px and must not split a
# word). The gutter's line number sits far left; the first wide group past it
# is the first word of the text ("alpha").
$y0 = [int](2 + 1)
$y1 = [int][Math]::Min(2 + $lh - 2, $script:capH - 1)
# Background reference: empty area to the RIGHT of the first line's text (the
# left edge is the line-number gutter; sampling there mistook the number's grey
# for the background and the ink scan came back empty).
$bgY = [int](($y0 + $y1) / 2)
$bgX = $script:capW - 100
$bi = ($bgY * $script:capW + $bgX) * 4
$bgR = [int]$before[$bi]; $bgG = [int]$before[$bi+1]; $bgB = [int]$before[$bi+2]
$inkedCols = New-Object System.Collections.ArrayList
for ($x = 0; $x -lt 1600; $x++) {
  for ($y = $y0; $y -le $y1; $y++) {
    $i = ($y * $script:capW + $x) * 4
    if ([Math]::Abs([int]$before[$i] - $bgR) -gt 24 -or [Math]::Abs([int]$before[$i+1] - $bgG) -gt 24 -or [Math]::Abs([int]$before[$i+2] - $bgB) -gt 24) { [void]$inkedCols.Add($x); break }
  }
}
# group columns: a word breaks at a gap > 12px
$runs = New-Object System.Collections.ArrayList
if ($inkedCols.Count -gt 0) {
  $gStart = $inkedCols[0]; $prev = $inkedCols[0]
  foreach ($x in $inkedCols) {
    if (($x - $prev) -gt 12) { [void]$runs.Add(@($gStart, $prev)); $gStart = $x }
    $prev = $x
  }
  [void]$runs.Add(@($gStart, $prev))
}
# The first group wide enough to be a word (>=40px), past any gutter noise.
$run = $null
foreach ($r in $runs) { if (($r[1] - $r[0]) -ge 40) { $run = $r; break } }
if ($null -eq $run) { Write-Output ('FAIL no word-sized ink run on row 0 (groups: ' + (($runs | ForEach-Object { $_[0].ToString() + '-' + $_[1] }) -join ',') + ')'); Stop-Process -Id $proc.Id -Force; exit 1 }
$clickX = [int](($run[0] + $run[1]) / 2)
$clickY = [int](($y0 + $y1) / 2)
Write-Output ("NOTE click word run x=" + $run[0] + ".." + $run[1] + " -> (" + $clickX + "," + $clickY + ") runs=" + $runs.Count)

# DPI: mouse messages from this (unaware) process are scaled by capW/clientW.
$c = [Drv]::ClientRect($script:hw)
$scale = 1.0
if ($c[2] -gt 0) { $scale = [double]$script:capW / [double]$c[2] }
$mx = [int]($clickX / $scale)
$my = [int]($clickY / $scale)
function mkLP([int]$x, [int]$y) { return [IntPtr](($y -shl 16) -bor ($x -band 0xFFFF)) }

if ($Mode -eq 'msg') {
  [void][Drv]::SendMessageW($script:hw, 0x0200, [IntPtr]::Zero, (mkLP $mx $my))
  [void][Drv]::SendMessageW($script:hw, 0x0201, [IntPtr]1, (mkLP $mx $my))
  [void][Drv]::SendMessageW($script:hw, 0x0202, [IntPtr]::Zero, (mkLP $mx $my))
  Start-Sleep -Milliseconds ([int]([Drv]::GetDoubleClickTime() / 4))
  [void][Drv]::SendMessageW($script:hw, 0x0203, [IntPtr]2, (mkLP $mx $my))
  [void][Drv]::SendMessageW($script:hw, 0x0202, [IntPtr]::Zero, (mkLP $mx $my))
} else {
  $co = [Drv]::ClientOrigin($script:hw)
  [Drv]::RealClick($co[0] + $mx, $co[1] + $my)
  Start-Sleep -Milliseconds 40
  [Drv]::RealClick($co[0] + $mx, $co[1] + $my)
}
Start-Sleep -Milliseconds 500

$after = Read-Frame
Save-Bits $after (Join-Path $PSScriptRoot 'r_dbl_after.png')

# Ink delta in the first-row band: a selection background lights up far more
# pixels than any caret move could. Measure over the clicked word's extent.
$scanX1 = [int][Math]::Min($run[1] + 80, $script:capW - 1)
$scanX0 = [int][Math]::Max(0, $run[0] - 20)
$inkA = 0; $inkB = 0
for ($y = $y0; $y -le $y1; $y++) {
  for ($x = $scanX0; $x -le $scanX1; $x++) {
    $i = ($y * $script:capW + $x) * 4
    if ([Math]::Abs([int]$before[$i] - $bgR) -gt 24 -or [Math]::Abs([int]$before[$i+1] - $bgG) -gt 24 -or [Math]::Abs([int]$before[$i+2] - $bgB) -gt 24) { $inkB++ }
    if ([Math]::Abs([int]$after[$i] - $bgR) -gt 24 -or [Math]::Abs([int]$after[$i+1] - $bgG) -gt 24 -or [Math]::Abs([int]$after[$i+2] - $bgB) -gt 24) { $inkA++ }
  }
}
Write-Output ("RESULT mode=" + $Mode + " ink_before=" + $inkB + " ink_after=" + $inkA + " delta=" + ($inkA - $inkB))
Stop-Process -Id $proc.Id -Force
