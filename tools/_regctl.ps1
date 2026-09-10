<#
  tools/_regctl.ps1 - controlled screenshot driver for A6 (P0b artifact)

  Differences vs tools/_reg.ps1 (kept for manual/interactive regression, A5):
    1) fixed fixture: -ResetFixture rewrites the fixture file with deterministic content
    2) fixed geometry: SetWindowPos to (0,0) at a size that fits on screen. The screen is
       1440x900 while the app default window is 2026x1471 physical px (200% DPI), so the old
       whole-window screenshots were partly out-of-screen garbage and the window position
       changed between runs (measured: 217k pixel difference between two identical runs).
    3) settle wait: wheel tween (0.1s) + scrollbar fade (1s hold + 0.35s fade)
    4) -FrameStats <file>: set FOCUSZ_FRAME_STATS and exit via WM_CLOSE so the app writes
       frame-time percentiles (p50/p95/max) - the A9 metric.

  Usage:
    .\tools\_regctl.ps1 -Scenario smoke -ResetFixture -OutFile tools\baseline\ctl_smoke_a.png
    .\tools\_regctl.ps1 -Scenario wheel -Scroll down -OutFile tools\baseline\ctl_wheel_a.png
    .\tools\_regctl.ps1 -Scenario wheel -Scroll down -FrameStats tools\baseline\frame_wheel.txt -OutFile x.png

  NOTE: keep this file ASCII-only. Windows PowerShell 5.1 decodes BOM-less UTF-8 scripts as
  ANSI/GBK, so non-ASCII comments turn into mojibake that can break parsing.
#>
param(
  [string]$Scenario = 'smoke',
  [Parameter(Mandatory=$true)][string]$OutFile,
  [string]$Fixture = '_t.txt',
  [switch]$ResetFixture,
  [int]$WinW = 1200,
  [int]$WinH = 800,
  [ValidateSet('none','down','up')][string]$Scroll = 'none',
  [int]$SettleMs = 1600,
  [string]$FrameStats = ''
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
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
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
  public static void Move(IntPtr h, int x, int y, int w, int hh) {
    SetWindowPos(h, IntPtr.Zero, x, y, w, hh, 0x0004 /*SWP_NOZORDER*/ | 0x0040 /*SWP_SHOWWINDOW*/);
  }
}
"@
}
$root = Split-Path $PSScriptRoot -Parent
Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 400

if ($ResetFixture) {
  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add('// focusZ controlled fixture (deterministic)')
  for ($i = 1; $i -le 1109; $i++) {
    $lines.Add(('line {0:d4}: const value_{0:d4} = {0} * 3; // alpha beta gamma delta' -f $i))
  }
  Set-Content -LiteralPath (Join-Path $root $Fixture) -Value $lines -Encoding utf8
  Write-Output ('FIXTURE_RESET ' + $Fixture + ' lines=' + $lines.Count)
}

$env:FOCUSZ_TRACE = Join-Path $PSScriptRoot 'trace.txt'
Remove-Item $env:FOCUSZ_TRACE -ErrorAction SilentlyContinue
if ($FrameStats -ne '') {
  $env:FOCUSZ_FRAME_STATS = $FrameStats
  Remove-Item $FrameStats -ErrorAction SilentlyContinue
} else {
  Remove-Item Env:FOCUSZ_FRAME_STATS -ErrorAction SilentlyContinue
}
$proc = Start-Process -FilePath (Join-Path $root 'zig-out\bin\focusZ.exe') -ArgumentList $Fixture -PassThru
Start-Sleep -Milliseconds 2600

$h = [Ctl]::FindCls('FocusedEditorZig')
if ($h -eq [IntPtr]::Zero) { Write-Output 'WINDOW_NOT_FOUND'; if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }; exit 1 }
Write-Output ('RECT_BEFORE ' + ([Drv]::Rect($h) -join ','))

[Ctl]::Move($h, 0, 0, $WinW, $WinH)
Start-Sleep -Milliseconds 900
Write-Output ('RECT_AFTER ' + ([Drv]::Rect($h) -join ','))

if ($Scroll -ne 'none') {
  $delta = -120
  if ($Scroll -eq 'up') { $delta = 120 }
  [Drv]::Wheel($h, $delta, [int]($WinW / 2), [int]($WinH / 2))
}

# Scenario actions. Modifiers must be really held down: the app reads GetKeyState.
if ($Scenario -eq 'typing') {
  [Drv]::Text($h, 'HELLO')
  Start-Sleep -Milliseconds 350
} elseif ($Scenario -eq 'overlay') {
  [Drv]::Key($h, 70, $true, $false)
  Start-Sleep -Milliseconds 450
  [Drv]::Text($h, 'const')
  Start-Sleep -Milliseconds 700
} elseif ($Scenario -eq 'build') {
  [Drv]::Key($h, 66, $true, $false)
  Start-Sleep -Milliseconds 500
  [Drv]::Tap($h, 116)
  Start-Sleep -Milliseconds 2600
} elseif ($Scenario -eq 'split') {
  [Drv]::Mods($true, $false, $true, $true)
  [Drv]::Tap($h, 88)
  [Drv]::Tap($h, 39)
  [Drv]::Mods($true, $false, $true, $false)
  Start-Sleep -Milliseconds 800
} elseif ($Scenario -eq 'fonts') {
  [Drv]::Key($h, 187, $true, $false)
  Start-Sleep -Milliseconds 600
}

Start-Sleep -Milliseconds $SettleMs

$bmp = New-Object System.Drawing.Bitmap($WinW, $WinH)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen(0, 0, 0, 0, $bmp.Size)
$bmp.Save($OutFile, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
Write-Output ('SHOT ' + $OutFile + ' ' + $WinW + 'x' + $WinH)
Get-Content $env:FOCUSZ_TRACE -ErrorAction SilentlyContinue | Select-Object -First 3

if ($FrameStats -ne '') {
  # frame stats are flushed on the normal exit path (WM_DESTROY): send WM_CLOSE instead of killing
  [void][Drv]::SendMessageW($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
  [void]$proc.WaitForExit(5000)
}
if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
if ($FrameStats -ne '' -and (Test-Path $FrameStats)) {
  Write-Output ('FRAME_STATS ' + (Get-Content -Raw $FrameStats).Trim())
}
