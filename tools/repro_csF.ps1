<#
  tools/repro_csF.ps1 - reproduce the Ctrl+Shift+F freeze.

  Launches the exe on a repo file, posts Ctrl+Shift+F through the controlled
  synthetic-key channel (FOCUSZ_TEST_INPUT), then polls the window every
  second: IsHungAppWindow + a WM_NULL SendMessageTimeout probe (500ms). Also
  snapshots the process CPU time to tell "busy looping" from "blocked".
#>
param(
  [string]$Exe = '',
  [string]$File = 'src\main.zig',
  [int]$WatchSec = 30
)
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
if ($Exe -eq '') { $Exe = Join-Path $root 'zig-out\bin\focusZ.exe' }

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class RP {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsHungAppWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeoutW(IntPtr h, uint m, IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr result);
  [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  public static IntPtr Found = IntPtr.Zero;
  public static string Need = "";
  public static bool Cb(IntPtr h, IntPtr l) {
    if (!IsWindowVisible(h)) return true;
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString().Contains(Need)) { Found = h; return false; }
    return true;
  }
  public static IntPtr Find(string t) { Need = t; Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero); return Found; }
}
"@

Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 400

$env:FOCUSZ_TEST_INPUT = '1'
$proc = Start-Process -FilePath $Exe -ArgumentList ('"' + (Join-Path $root $File) + '"') -WorkingDirectory $root -PassThru
Write-Output ("pid=" + $proc.Id)

$hw = [IntPtr]::Zero
for ($i = 0; $i -lt 40; $i++) {
  Start-Sleep -Milliseconds 250
  $hw = [RP]::Find((Split-Path $File -Leaf))
  if ($hw -ne [IntPtr]::Zero) { break }
}
if ($hw -eq [IntPtr]::Zero) { Write-Output 'FATAL: window not found'; exit 1 }
Write-Output ("hwnd=" + $hw + " title-ok")
Start-Sleep -Milliseconds 1500

# baseline responsiveness + CPU
$p0 = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
if ($p0) { Write-Output ("before: cpu=" + $p0.TotalProcessorTime.TotalSeconds.ToString("F2") + "s ws=" + [math]::Round($p0.WorkingSet64/1MB) + "MB") }

# Ctrl(1) + Shift(2) + 'F'(0x46)
Write-Output "posting Ctrl+Shift+F ..."
[void][RP]::PostMessageW($hw, 0x8051, [IntPtr]0x46, [IntPtr]3)   # WM_APP_TEST_KEY: vk='F', mods=ctrl|shift

$hungEver = $false
for ($i = 1; $i -le $WatchSec; $i++) {
  Start-Sleep -Milliseconds 1000
  $hung = [RP]::IsHungAppWindow($hw)
  $res = [IntPtr]::Zero
  $ok = [RP]::SendMessageTimeoutW($hw, 0x0000, [IntPtr]::Zero, [IntPtr]::Zero, 2, 700, [ref]$res)  # SMTO_BLOCK, 700ms
  $p = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
  $cpu = if ($p) { $p.TotalProcessorTime.TotalSeconds.ToString("F2") } else { "gone" }
  $ws = if ($p) { [math]::Round($p.WorkingSet64/1MB) } else { 0 }
  if ($hung) { $hungEver = $true }
  Write-Output ("t+" + $i + "s hung=" + $hung + " null-probe=" + ($ok -ne 0) + " cpu=" + $cpu + "s ws=" + $ws + "MB")
}
Write-Output ("RESULT hungEver=" + $hungEver)
# Exit code gates the freeze (adversarial review r2, P3-8): the script used to
# always exit 0, so it could never fail a check that "Ctrl+Shift+F froze".
if ($hungEver) { exit 1 }
if ($proc.HasExited) { exit 2 }  # the app died instead of freezing
exit 0
