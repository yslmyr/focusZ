# Repro driver: "editor renders mixed CJK/Latin lines at inconsistent heights"
# (user report 2026-09-22).
#
# Launches focusZ on a fixture whose rows 2..4 are
#     gggg / gg<ZH>gg / gggg
# with FOCUSZ_FRAME_DUMP set, pokes one repaint, kills the app; the pixel
# analysis lives in tools/_mixline_scan.mjs (node) - run it on the dump:
#
#   node tools/_mixline_scan.mjs <dump.raw>
#
# PASS = the leading-gg ink of the mixed row sits at the same within-cell
# offset as the Latin rows (line grid content-invariant, both backends).
# Measured on this box: 0px drift before AND after the fix (DrawTextW places
# runs on the format's baseline); the fix pins the LAYOUT metrics, which
# did drift ~11% on mixed lines - see README.
#
#   .\tools\repro_mixline.ps1                          # zig-out exe, default backend
#   .\tools\repro_mixline.ps1 -Backend gdip            # pin the GDI+ backend
#   .\tools\repro_mixline.ps1 -Exe .\focusZ_old.exe    # a pre-fix binary
param(
  [string]$Exe = (Join-Path (Split-Path $PSScriptRoot -Parent) 'zig-out\bin\focusZ.exe'),
  [ValidateSet('','gdip','d2d')][string]$Backend = '',
  [string]$Dump = (Join-Path $PSScriptRoot 'frame_mix.raw')
)
$ErrorActionPreference = 'Continue'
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

Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 300

# Fixture (UTF-8, no BOM, CRLF): row 1 keeps the caret/highlight out of the
# probe rows; rows 2..4 are gggg / gg<ZH>gg / gggg.
$fix = Join-Path $env:TEMP 'focusz_mixlines.txt'
$zh = [string][char]0x4E2D
$text = "x`r`ngggg`r`ngg" + $zh + "gg`r`ngggg`r`n"
[System.IO.File]::WriteAllText($fix, $text, (New-Object System.Text.UTF8Encoding($false)))

Remove-Item $Dump -ErrorAction SilentlyContinue
Remove-Item ($Dump + '.size') -ErrorAction SilentlyContinue

if ($Backend -ne '') { $env:FOCUSZ_BACKEND = $Backend } else { Remove-Item env:FOCUSZ_BACKEND -ErrorAction SilentlyContinue }
$env:FOCUSZ_TEST_INPUT = '1'
$env:FOCUSZ_FRAME_DUMP = $Dump

$proc = Start-Process -FilePath $Exe -ArgumentList ('"' + $fix + '"') -WorkingDirectory $PSScriptRoot -PassThru
$hw = [IntPtr]::Zero
for ($i = 0; $i -lt 60; $i++) {
  Start-Sleep -Milliseconds 200
  $hw = [Ctl]::FindCls('FocusedEditorZig')
  if ($hw -ne [IntPtr]::Zero) { break }
}
if ($hw -eq [IntPtr]::Zero) { Write-Output 'FAIL no window'; exit 1 }
Start-Sleep -Milliseconds 1200
[void][Drv]::Poke($hw)
Start-Sleep -Milliseconds 500
Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue

if (-not (Test-Path ($Dump + '.size'))) { Write-Output 'FAIL no frame dump (D2D readback can come up black on locked desktops - screenshot instead)'; exit 1 }
Write-Output ("dump ready: " + $Dump)
Write-Output ("next: node tools/_mixline_scan.mjs " + $Dump)
