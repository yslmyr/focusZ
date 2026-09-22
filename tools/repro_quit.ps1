# Repro: "新建文件并修改未保存状态下，无法退出程序，确认消息弹出很慢，
# 并且不是对话框形式" (user report 2026-09-22).
#
# Untitled buffer + dirty -> WM_CLOSE (the X button path) must show the quit
# confirm PROMPTLY and Y must exit the process.
#
#   .\tools\repro_quit.ps1            # full flow: close->confirm->Y
#   .\tools\repro_quit.ps1 -Key altf4 # drive Alt+F4 instead of WM_CLOSE
param(
  [ValidateSet('close','altf4')][string]$Key = 'close',
  [switch]$NewFile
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
Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 300

$env:FOCUSZ_TRACE = Join-Path $PSScriptRoot 'trace.txt'
Remove-Item $env:FOCUSZ_TRACE -ErrorAction SilentlyContinue
$env:FOCUSZ_TEST_INPUT = '1'

$env:FOCUSZ_FRAME_DUMP = Join-Path $PSScriptRoot 'frame.raw'
Remove-Item $env:FOCUSZ_FRAME_DUMP -ErrorAction SilentlyContinue
Remove-Item ($env:FOCUSZ_FRAME_DUMP + '.size') -ErrorAction SilentlyContinue

# NO fixture argument: the app starts on its untitled placeholder buffer.
$proc = Start-Process -FilePath (Join-Path $root 'zig-out\bin\focusZ.exe') -WorkingDirectory $PSScriptRoot -PassThru
$script:hw = [IntPtr]::Zero
for ($i = 0; $i -lt 60; $i++) {
  Start-Sleep -Milliseconds 200
  $script:hw = [Ctl]::FindCls('FocusedEditorZig')
  if ($script:hw -ne [IntPtr]::Zero) { break }
}
if ($script:hw -eq [IntPtr]::Zero) { Write-Output 'FAIL no window'; exit 1 }
Start-Sleep -Milliseconds 1200

# Optional: open a SECOND buffer through the create_new_file action (Ctrl+N)
# first - the user's report (2026-09-22) ran through that path.
if ($NewFile) {
  [void][Drv]::PostTestKey($script:hw, 0x4E, 1)
  Start-Sleep -Milliseconds 400
}

# dirty the untitled buffer: type "hello"
foreach ($c in "hello".ToCharArray()) { [void][Drv]::PostChar($script:hw, [int]$c) }
Start-Sleep -Milliseconds 700
[void][Drv]::Poke($script:hw)
Start-Sleep -Milliseconds 300
$raw = $env:FOCUSZ_FRAME_DUMP
$wh = (Get-Content -Raw ($raw + '.size')).Trim().Split('x')
$capW = [int]$wh[0]; $capH = [int]$wh[1]
$frameBefore = [System.IO.File]::ReadAllBytes($raw)
Write-Output ("NOTE typed; frame " + $capW + "x" + $capH)

# ---- trigger the quit path ----------------------------------------------
$sw = [System.Diagnostics.Stopwatch]::StartNew()
if ($Key -eq 'close') {
  [void][Drv]::PostMessageW($script:hw, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
} else {
  # Alt+F4: real SYSKEYDOWN/UP via PostMessage with the Alt context bit set;
  # DefWindowProc turns it into WM_CLOSE.
  [void][Drv]::PostSysKey($script:hw, 0x73, $false)
  Start-Sleep -Milliseconds 60
  [void][Drv]::PostSysKey($script:hw, 0x73, $true)
}

# WITHOUT poking: does the app paint the confirm by itself, and how fast?
$paintedMs = -1
while ($sw.ElapsedMilliseconds -lt 3000) {
  Start-Sleep -Milliseconds 50
  if (Test-Path $raw) {
    $frameNow = [System.IO.File]::ReadAllBytes($raw)
    if ($frameNow.Length -eq $frameBefore.Length) {
      $diff = 0
      for ($i = 0; $i -lt $frameNow.Length; $i += 997) { if ($frameNow[$i] -ne $frameBefore[$i]) { $diff++ } }
      if ($diff -gt 4) { $paintedMs = [int]$sw.ElapsedMilliseconds; break }
    }
  }
}
if ($paintedMs -ge 0) { Write-Output ("NOTE confirm painted WITHOUT poke after " + $paintedMs + " ms") }
else { Write-Output 'NOTE no self-driven repaint within 3000 ms (confirm invisible until poked)' }

# Poke and screenshot: the confirm text must be in the frame NOW.
[void][Drv]::Poke($script:hw)
Start-Sleep -Milliseconds 200
$bits = [System.IO.File]::ReadAllBytes($raw)
$bmp = New-Object System.Drawing.Bitmap($capW, $capH, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$rect = New-Object System.Drawing.Rectangle(0, 0, $capW, $capH)
$data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::WriteOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
[System.Runtime.InteropServices.Marshal]::Copy($bits, 0, $data.Scan0, $bits.Length)
$bmp.UnlockBits($data)
$png = Join-Path $PSScriptRoot 'r_quit_confirm.png'
$bmp.Save($png, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
Write-Output ("SHOT " + $png)

# ---- answer D (Don't Save): does the process exit? ------------------------
[void][Drv]::PostKey($script:hw, 0x44, $false)
Start-Sleep -Milliseconds 60
[void][Drv]::PostChar($script:hw, 0x44)
Start-Sleep -Milliseconds 60
[void][Drv]::PostKey($script:hw, 0x44, $true)
$exited = $proc.WaitForExit(5000)
if ($exited) { Write-Output ("RESULT path=" + $Key + " exited-after-D within " + [int]$sw.ElapsedMilliseconds + " ms total") }
else {
  Write-Output ("RESULT path=" + $Key + " STILL RUNNING 5s after D - cannot quit")
  if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
}
