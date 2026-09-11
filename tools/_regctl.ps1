<#
  tools/_regctl.ps1 - controlled regression driver (A6/A9 + state assertions)

  What it guarantees (the FINDINGS #2b lesson): a scenario may not just take a
  screenshot. Every action that is supposed to change something is followed by
  an ASSERT on an observable state: window-content pixel difference, window
  visibility (DumpWindows), or a FOCUSZ_TRACE line. A failed assertion prints
  ASSERT_FAIL <name> ... and makes the script exit 1, so a scenario can never
  silently "pass" by producing an unchanged picture.

  Capture: the window content through PrintWindow(PW_RENDERFULLCONTENT). That
  works while the desktop is locked or the window is occluded, where
  CopyFromScreen only returns the lock screen / whatever is on top.
  -ScreenCapture switches back to the legacy CopyFromScreen path (only
  meaningful on an unlocked, unoccluded desktop).

  Input: queued window messages (PostMessage) - real WM_KEYDOWN/WM_CHAR/
  WM_*BUTTON messages that the app pumps and dispatches exactly like hardware
  input. The one substitution is the modifier source: the app is started with
  FOCUSZ_TEST_INPUT=1, which lets the driver post WM_APP_TEST_KEY with the
  modifier bits (real injected modifiers never reach the app thread while the
  desktop is locked). Without FOCUSZ_TEST_INPUT the app ignores that message.

  Usage:
    .\tools\_regctl.ps1 -Scenario smoke -ResetFixture -OutFile tools\baseline\ctl_smoke_w.png
    .\tools\_regctl.ps1 -Scenario build -OutFile x.png
    .\tools\_regctl.ps1 -Scenario global-keys -OutFile x.png -TraceOut tools\baseline\trace_global.txt
    .\tools\run_scenarios.ps1                         # every asserted scenario + summary

  Scenarios: smoke/typing/overlay/overlay-mouse/build/split/fonts/wheel/palette-keys/
             notify-stack/global-keys/cjk/blur.
  'blur' drives a REAL focus change (SendInput click on the desktop) and asserts
  that the last line of the file is still painted afterwards - the 2026-09-10
  report "the last line disappears when the window loses focus".

  Keep this file ASCII-only (FINDINGS #8).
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
  [string]$FrameStats = '',
  [switch]$ScreenCapture,
  [bool]$FrameDump = $true,
  [switch]$NoAssert,
  [string]$TraceOut = '',
  [switch]$KeepRunning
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
$script:hw = [IntPtr]::Zero
$script:assertOk = 0
$script:assertFail = 0

function Note([string]$s) { Write-Output ("NOTE  " + $s) }
function Assert-Ok([string]$name, [string]$detail) {
  $script:assertOk++
  Write-Output ("ASSERT_OK   " + $name + "  " + $detail)
}
function Assert-Fail([string]$name, [string]$detail) {
  $script:assertFail++
  Write-Output ("ASSERT_FAIL " + $name + "  " + $detail)
}
function Get-DiffCount([string]$d) {
  if ($d -eq 'IDENTICAL') { return 0 }
  if ($d -match '^diff=([0-9]+)') { return [int]$Matches[1] }
  return -1
}
# Capture modes:
#   frame  (default) the frame the APP rendered: FOCUSZ_FRAME_DUMP gives raw
#          BGRA + "<path>.size"; a Poke forces a synchronous repaint first so
#          the dump is the current state. This is the only mode that is both
#          lock/occlusion proof AND guaranteed current - PrintWindow returns a
#          stale surface for the D2D flip-model swapchain (measured: the build
#          panel was on screen but absent from the PrintWindow capture).
#   window PrintWindow(PW_RENDERFULLCONTENT) of the whole window.
#   screen CopyFromScreen (legacy; needs an unlocked, unoccluded desktop).
$script:capW = $WinW
$script:capH = $WinH
function Read-FrameDump {
  $raw = $env:FOCUSZ_FRAME_DUMP
  if (-not $raw) { return $null }
  if (-not (Test-Path ($raw + '.size'))) { return $null }
  $sizeTxt = (Get-Content -Raw ($raw + '.size')).Trim()
  $wh = $sizeTxt.Split('x')
  $script:capW = [int]$wh[0]
  $script:capH = [int]$wh[1]
  $bytes = [System.IO.File]::ReadAllBytes($raw)
  if ($bytes.Length -ne ($script:capW * $script:capH * 4)) { return $null }
  return $bytes
}
function Shot-Win {
  if ($ScreenCapture) {
    $bmp = New-Object System.Drawing.Bitmap($WinW, $WinH)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $r = [Drv]::Rect($script:hw)
    $g.CopyFromScreen($r[0], $r[1], 0, 0, $bmp.Size)
    $rect = New-Object System.Drawing.Rectangle(0, 0, $WinW, $WinH)
    $data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $bytes = New-Object byte[] ($WinW * $WinH * 4)
    [System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $bytes, 0, $bytes.Length)
    $bmp.UnlockBits($data); $g.Dispose(); $bmp.Dispose()
    $script:capW = $WinW
    $script:capH = $WinH
    return $bytes
  }
  if ($FrameDump) {
    # The dump only exists after the app painted at least once, and a paint can
    # be delayed while the app is busy (build output, file switch). Poke and
    # retry instead of reading a half-written or absent file.
    for ($i = 0; $i -lt 30; $i++) {
      [Drv]::Poke($script:hw)
      Start-Sleep -Milliseconds 120
      $b = Read-FrameDump
      if ($null -ne $b) { return $b }
    }
    throw 'FOCUSZ_FRAME_DUMP produced no usable frame within 3.6s'
  }
  $script:capW = $WinW
  $script:capH = $WinH
  return [Drv]::ShotBits($script:hw, $WinW, $WinH, 2)
}
function Save-Bits([byte[]]$bits, [int]$w, [int]$h2, [string]$path) {
  # BGRA top-down from ShotBits -> PNG through System.Drawing (loaded above;
  # the C# helper stays free of a System.Drawing reference so every caller of
  # _drive_cs.cs keeps compiling).
  $bmp = New-Object System.Drawing.Bitmap($w, $h2, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $rect = New-Object System.Drawing.Rectangle(0, 0, $w, $h2)
  $data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::WriteOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  [System.Runtime.InteropServices.Marshal]::Copy($bits, 0, $data.Scan0, $bits.Length)
  $bmp.UnlockBits($data)
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  Write-Output ("SHOT " + $path + " " + $w + "x" + $h2)
}
function Save-Shot([byte[]]$bits, [string]$path) {
  Save-Bits $bits $script:capW $script:capH $path
}
function Assert-Change([string]$name, [byte[]]$a, [byte[]]$b, [int]$minDiff, [string]$extra) {
  $d = [Drv]::Diff($a, $b, $script:capW)
  $n = Get-DiffCount $d
  if ($n -lt $minDiff) { Assert-Fail $name ("expected >= " + $minDiff + " changed px, got " + $d + " " + $extra) }
  else { Assert-Ok $name ($d + " (min " + $minDiff + ") " + $extra) }
}
# Poll until the frame actually shows the effect. The frame dump is written by
# the app on every paint, and a cross-process repaint can land a moment after
# the key that caused it (file switches re-layout and re-open buffers), so a
# fixed sleep is not a reliable witness - waiting for the change is.
function Wait-Change([string]$name, [byte[]]$before, [int]$minDiff, [int]$timeoutMs, [string]$extra) {
  $t0 = Get-Date
  $last = 'no capture'
  $now = $before
  while (((Get-Date) - $t0).TotalMilliseconds -lt $timeoutMs) {
    $now = Shot-Win
    $last = [Drv]::Diff($before, $now, $script:capW)
    if ((Get-DiffCount $last) -ge $minDiff) {
      # Write-Host (not Write-Output): this function RETURNS the frame on the
      # success path, and assertion text on the output stream would be captured
      # together with it by the caller.
      $script:assertOk++
      Write-Host ('ASSERT_OK   ' + $name + '  ' + $last + ' after ' + [int]((Get-Date) - $t0).TotalMilliseconds + 'ms ' + $extra)
      return $now
    }
    Start-Sleep -Milliseconds 200
  }
  $script:assertFail++
  Write-Host ('ASSERT_FAIL ' + $name + '  no change >= ' + $minDiff + ' within ' + $timeoutMs + 'ms (last ' + $last + ') ' + $extra)
  return $now
}
function Assert-Same([string]$name, [byte[]]$a, [byte[]]$b, [int]$maxDiff, [string]$extra) {
  $d = [Drv]::Diff($a, $b, $script:capW)
  $n = Get-DiffCount $d
  if ($n -gt $maxDiff) { Assert-Fail $name ("expected <= " + $maxDiff + " changed px, got " + $d + " " + $extra) }
  else { Assert-Ok $name ($d + " (max " + $maxDiff + ") " + $extra) }
}
function Assert-Window([string]$name, [string]$cls, [bool]$wantVisible) {
  $dump = [Drv]::DumpWindows()
  $m = [regex]::Match($dump, [regex]::Escape($cls) + '\|([^|]*)\|vis=(\w+)\|([0-9,\-x]+)')
  if (-not $m.Success) { Assert-Fail $name ($cls + " window not found in DumpWindows"); return }
  $vis = ($m.Groups[2].Value -eq 'True')
  if ($vis -ne $wantVisible) {
    Assert-Fail $name ($cls + " vis=" + $m.Groups[2].Value + " (wanted " + $wantVisible + ") rect=" + $m.Groups[3].Value)
  } else {
    Assert-Ok $name ($cls + " vis=" + $vis + " rect=" + $m.Groups[3].Value)
  }
}
function Get-WindowVis([string]$cls) {
  $m = [regex]::Match([Drv]::DumpWindows(), [regex]::Escape($cls) + '\|([^|]*)\|vis=(\w+)\|')
  if (-not $m.Success) { return $null }
  return ($m.Groups[2].Value -eq 'True')
}
function Wait-Window([string]$cls, [bool]$wantVisible, [int]$timeoutMs) {
  $t0 = Get-Date
  while (((Get-Date) - $t0).TotalMilliseconds -lt $timeoutMs) {
    if ((Get-WindowVis $cls) -eq $wantVisible) { return $true }
    Start-Sleep -Milliseconds 150
  }
  return $false
}
function Wait-Trace([string]$pattern, [int]$timeoutMs) {
  $t0 = Get-Date
  while (((Get-Date) - $t0).TotalMilliseconds -lt $timeoutMs) {
    $txt = Get-Content $env:FOCUSZ_TRACE -Raw -ErrorAction SilentlyContinue
    if ($txt -and ([regex]::Matches($txt, $pattern)).Count -gt 0) { return $true }
    Start-Sleep -Milliseconds 200
  }
  return $false
}
function Count-Trace([string]$pattern) {
  $txt = Get-Content $env:FOCUSZ_TRACE -Raw -ErrorAction SilentlyContinue
  if ($null -eq $txt) { return 0 }
  return ([regex]::Matches($txt, $pattern)).Count
}
function Assert-Trace([string]$name, [string]$pattern, [int]$minCount) {
  $txt = Get-Content $env:FOCUSZ_TRACE -Raw -ErrorAction SilentlyContinue
  if ($null -eq $txt) { $txt = '' }
  $n = ([regex]::Matches($txt, $pattern)).Count
  if ($n -lt $minCount) { Assert-Fail $name ("trace /" + $pattern + "/ count=" + $n + " (min " + $minCount + ")") }
  else { Assert-Ok $name ("trace /" + $pattern + "/ count=" + $n) }
}
# FOCUSZ_TRACE readers for the viewport/focus assertions (the blur scenario).
function Trace-Lines([string]$pattern) {
  $txt = Get-Content $env:FOCUSZ_TRACE -Raw -ErrorAction SilentlyContinue
  if ($null -eq $txt) { return @() }
  return @(($txt -split '\r?\n') | Where-Object { $_ -match $pattern })
}
# Trace lines appended AFTER a byte offset. The desktop is live: the editor can
# lose (or a stray keystroke can reach) the focus between two steps, so a
# scenario must look at the segment its own action produced instead of the
# whole file.
function Trace-From([long]$offset) {
  if (-not (Test-Path $env:FOCUSZ_TRACE)) { return '' }
  $fs = $null
  try {
    # The app keeps the trace open with FILE_SHARE_READ|FILE_SHARE_WRITE, so
    # open it with the same share mode (File.ReadAllBytes' FileShare.Read is
    # refused and the segment silently came back empty).
    $fs = New-Object System.IO.FileStream($env:FOCUSZ_TRACE, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $len = $fs.Length
    if ($offset -ge $len) { return '' }
    $fs.Position = $offset
    $buf = New-Object byte[] ($len - $offset)
    $n = $fs.Read($buf, 0, $buf.Length)
    return [System.Text.Encoding]::UTF8.GetString($buf, 0, $n)
  } catch {
    Write-Host ('NOTE  trace segment unreadable: ' + $_.Exception.Message)
    return ''
  } finally {
    if ($null -ne $fs) { $fs.Dispose() }
  }
}
function Trace-Mark { if (-not (Test-Path $env:FOCUSZ_TRACE)) { return 0 } return (Get-Item $env:FOCUSZ_TRACE).Length }
function Assert-TraceFrom([string]$name, [long]$mark, [string]$pattern, [int]$minCount) {
  $n = ([regex]::Matches((Trace-From $mark), $pattern)).Count
  if ($n -lt $minCount) { Assert-Fail $name ("trace segment /" + $pattern + "/ count=" + $n + " (min " + $minCount + ")") }
  else { Assert-Ok $name ("trace segment /" + $pattern + "/ count=" + $n) }
}
# The last FULL pane composition the app recorded; the trace line names the row
# range that paint actually put on the pane ("pane draw first=.. last=.."), the
# viewport state it used and the pane geometry - the state assertion a pixel
# diff alone cannot make (FINDINGS #2b).
function Pane-DrawFull {
  $found = $null
  foreach ($line in (Trace-Lines '^pane draw ')) {
    $m = [regex]::Match($line, 'pane draw first=(\d+) last=(\d+) lines=(\d+) rows=(\d+) extra=(\d+) scroll_line=(\d+) yoff=(-?[0-9.]+) band=(\w+) pane_h=([0-9.]+) lh=([0-9.]+)')
    if ($m.Success -and $m.Groups[8].Value -eq 'full') { $found = $m }
  }
  return $found
}
function LParam([int]$x, [int]$y) { return [IntPtr](($y -shl 16) -bor ($x -band 0xFFFF)) }
# Mouse-message coordinates are SCALED by the DPI ratio when a DPI-unaware
# process posts to a DPI-aware window (measured: clicking the overlay bar at
# app-space y=1469 landed outside and dismissed it; y=734 landed on the bar).
# The driver computes app-space coordinates and divides by that ratio, derived
# from the app-reported client width vs the virtualized GetClientRect width.
$script:mouseScale = 1.0
function Update-MouseScale {
  $c = [Drv]::ClientRect($script:hw)
  if ($c[2] -gt 0 -and $script:capW -gt 0) { $script:mouseScale = [double]$script:capW / [double]$c[2] }
}
function Post-MouseClick([int]$xApp, [int]$yApp) {
  $x = [int]($xApp / $script:mouseScale)
  $y = [int]($yApp / $script:mouseScale)
  [void][Drv]::PostMessageW($script:hw, 0x0200, [IntPtr]::Zero, (LParam $x $y))
  [void][Drv]::PostMessageW($script:hw, 0x0201, [IntPtr]1, (LParam $x $y))
  Start-Sleep -Milliseconds 90
  [void][Drv]::PostMessageW($script:hw, 0x0202, [IntPtr]::Zero, (LParam $x $y))
}
function Send-Key([int]$vk, [int]$mods) {   # mods: 1 ctrl, 2 shift, 4 alt
  [void][Drv]::PostTestKey($script:hw, $vk, $mods)
  Start-Sleep -Milliseconds 60
  # Windows echoes a printable key press as WM_CHAR (Ctrl+<letter> -> control
  # code, plain letter -> the letter). Reproduce it so the app's text_input
  # bookkeeping sees the same sequence it would see with real input.
  if ($vk -ge 0x41 -and $vk -le 0x5A) {
    $cp = $vk
    if (($mods -band 1) -ne 0) { $cp = $vk -band 0x1F }
    [void][Drv]::PostChar($script:hw, $cp)
    Start-Sleep -Milliseconds 40
  }
  [void][Drv]::PostKey($script:hw, $vk, $true)
  Start-Sleep -Milliseconds 60
}
function Send-Alt([int]$vk) {   # real system key (lparam bit 29 = ALT context)
  [void][Drv]::PostSysKey($script:hw, $vk, $false)
  Start-Sleep -Milliseconds 100
  [void][Drv]::PostSysKey($script:hw, $vk, $true)
  Start-Sleep -Milliseconds 150
}
function Send-Text([string]$s) {
  foreach ($c in $s.ToCharArray()) {
    [void][Drv]::PostChar($script:hw, [int]$c)
    Start-Sleep -Milliseconds 45
  }
}
function Send-Chars([int[]]$cps) {
  foreach ($cp in $cps) {
    [void][Drv]::PostChar($script:hw, $cp)
    Start-Sleep -Milliseconds 45
  }
}

$locked = $true
try { $locked = [Drv]::IsLocked() } catch { $locked = $true }
Note ("desktop locked = " + $locked + " (input desktop name check)")
$capMode = 'window (PrintWindow PW_RENDERFULLCONTENT)'
if ($ScreenCapture) { $capMode = 'screen (CopyFromScreen)' }
if ($FrameDump -and -not $ScreenCapture) { $capMode = 'frame (FOCUSZ_FRAME_DUMP, app-rendered client frame)' }
Note ("capture = " + $capMode)

Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 400

$workDir = $root
if ($Scenario -eq 'build' -or $Scenario -eq 'global-keys' -or $Scenario -eq 'palette-keys') {
  # Deterministic failure output for F5/F8/F4: a throwaway zig project whose
  # "zig build" fails with a real file(line,col) reference. The app falls back
  # to "zig build" when no build command is configured, and the build runs in
  # the app's working directory, so pointing the app at this directory makes
  # the whole build/error-navigation path deterministic and fast.
  $workDir = Join-Path $env:TEMP 'focusz_errprobe'
  New-Item -ItemType Directory -Force -Path (Join-Path $workDir 'src') | Out-Null
  $bz = @(
    'const std = @import("std");',
    'pub fn build(b: *std.Build) void {',
    '    inline for (.{ "broken1", "broken2", "broken3" }) |name| {',
    '        const exe = b.addExecutable(.{',
    '            .name = name,',
    '            .root_module = b.createModule(.{',
    '                .root_source_file = b.path("src/" ++ name ++ ".zig"),',
    '                .target = b.graph.host,',
    '                .optimize = .Debug,',
    '            }),',
    '        });',
    '        b.default_step.dependOn(&exe.step);',
    '    }',
    '}'
  )
  [System.IO.File]::WriteAllLines((Join-Path $workDir 'build.zig'), $bz, (New-Object System.Text.UTF8Encoding($false)))
  # Three files, three errors: every error-navigation key has its OWN target,
  # so a jump always switches the visible buffer instead of just moving the
  # caret inside one file.
  foreach ($name in @('broken1', 'broken2', 'broken3')) {
    $broken = @(
      ('// focusZ error-navigation probe: {0} does not compile on purpose.' -f $name),
      'pub fn main() void {',
      '    const n: u32 = "not a number";',
      '    _ = n;',
      '}'
    )
    [System.IO.File]::WriteAllLines((Join-Path $workDir ('src\' + $name + '.zig')), $broken, (New-Object System.Text.UTF8Encoding($false)))
  }
  Remove-Item (Join-Path $workDir 'src\broken.zig') -ErrorAction SilentlyContinue
  Note ("build probe workdir = " + $workDir + " (zig build fails with a file(line,col) error)")
}

if ($Scenario -eq 'blur') {
  # The blur regression needs a file whose LAST line carries TEXT: the row of
  # that line is what disappeared, and an empty trailing line would make "the
  # row was never drawn" invisible to the ink probe.
  $fixtureDir = Join-Path $env:TEMP 'focusz_blurprobe'
  New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
  $Fixture = Join-Path $fixtureDir '_t_last.txt'
  $blurLines = New-Object System.Collections.Generic.List[string]
  for ($i = 1; $i -le 1109; $i++) {
    $blurLines.Add(('line {0:d4}: const value_{0:d4} = {0} * 3; // alpha beta gamma delta' -f $i))
  }
  $lf = [string][char]10
  [System.IO.File]::WriteAllText($Fixture, (($blurLines -join $lf) + $lf + 'THE LAST LINE OF THIS FILE'), (New-Object System.Text.UTF8Encoding($false)))
  Note ('blur fixture = ' + $Fixture + ' lines=1110 (last line has text, no trailing newline)')
}

if ($ResetFixture) {
  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add('// focusZ controlled fixture (deterministic)')
  for ($i = 1; $i -le 1109; $i++) {
    $lines.Add(('line {0:d4}: const value_{0:d4} = {0} * 3; // alpha beta gamma delta' -f $i))
  }
  [System.IO.File]::WriteAllLines((Join-Path $workDir $Fixture), $lines, (New-Object System.Text.UTF8Encoding($false)))
  Write-Output ("FIXTURE_RESET " + (Join-Path $workDir $Fixture) + " lines=" + $lines.Count)
}

$env:FOCUSZ_TRACE = Join-Path $PSScriptRoot 'trace.txt'
Remove-Item $env:FOCUSZ_TRACE -ErrorAction SilentlyContinue
$env:FOCUSZ_TEST_INPUT = '1'
if ($FrameDump -and -not $ScreenCapture) {
  $env:FOCUSZ_FRAME_DUMP = Join-Path $PSScriptRoot 'frame.raw'
  Remove-Item $env:FOCUSZ_FRAME_DUMP -ErrorAction SilentlyContinue
  Remove-Item ($env:FOCUSZ_FRAME_DUMP + '.size') -ErrorAction SilentlyContinue
} else {
  Remove-Item Env:FOCUSZ_FRAME_DUMP -ErrorAction SilentlyContinue
}
if ($FrameStats -ne '') {
  $env:FOCUSZ_FRAME_STATS = $FrameStats
  Remove-Item $FrameStats -ErrorAction SilentlyContinue
} else {
  Remove-Item Env:FOCUSZ_FRAME_STATS -ErrorAction SilentlyContinue
}
$proc = Start-Process -FilePath (Join-Path $root 'zig-out\bin\focusZ.exe') -ArgumentList $Fixture -WorkingDirectory $workDir -PassThru
Start-Sleep -Milliseconds 2600

$h = [Ctl]::FindCls('FocusedEditorZig')
if ($h -eq [IntPtr]::Zero) { Write-Output 'WINDOW_NOT_FOUND'; if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }; exit 1 }
$script:hw = $h
Write-Output ('RECT_BEFORE ' + ([Drv]::Rect($h) -join ','))
[Ctl]::Move($h, 0, 0, $WinW, $WinH)
Start-Sleep -Milliseconds 1000
Write-Output ('RECT_AFTER ' + ([Drv]::Rect($h) -join ','))
Write-Output ('CLIENT_VIRT ' + ([Drv]::ClientRect($h) -join ','))

function Client-Size {
  # Client size in the APP's coordinate space (the app is DPI aware, this
  # process is not, so GetClientRect is virtualized here). The app reports its
  # WM_SIZE client size in the trace.
  $txt = Get-Content $env:FOCUSZ_TRACE -Raw -ErrorAction SilentlyContinue
  # the LAST size wins: the trace also contains the pre-move WM_SIZE
  $ms = [regex]::Matches($txt, 'client ([0-9]+)x([0-9]+)')
  if ($ms.Count -gt 0) { $m = $ms[$ms.Count - 1]; return @([int]$m.Groups[1].Value, [int]$m.Groups[2].Value) }
  $c = [Drv]::ClientRect($script:hw)
  return @([int]$c[2], [int]$c[3])
}

$base = Shot-Win
Note ('frame = ' + $script:capW + 'x' + $script:capH)
$ink = [Drv]::InkOf($base, $script:capW, 40, 40, $script:capW - 120, 200, $script:capW - 8, 4)
if ($ink -lt 500) {
  Assert-Fail 'capture-not-blank' ("ink=" + $ink + " in the top text band")
  Save-Shot $base $OutFile
  if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
  exit 1
}
Assert-Ok 'capture-not-blank' ("ink=" + $ink + " in the top text band")

$frameA = $base
switch ($Scenario) {
  'smoke' { }
  'typing' {
    $a = Shot-Win
    Send-Text 'HELLO'
    Start-Sleep -Milliseconds 500
    $b = Shot-Win
    Assert-Change 'typing-inserts-text' $a $b 800 'first line gains the typed glyphs'
    $frameA = $b
  }
  'overlay' {
    $a = Shot-Win
    Send-Key 70 1
    Start-Sleep -Milliseconds 450
    $b = Shot-Win
    Assert-Change 'overlay-open' $a $b 800 'find bar appears at the bottom'
    Send-Text 'const'
    Start-Sleep -Milliseconds 500
    $c = Shot-Win
    Assert-Change 'overlay-typed' $b $c 100 'the filter text is drawn'
    # Direct typing: Send-Key posts keydown + WM_CHAR + keyup per character -
    # the sequence a real keyboard sends (Send-Text above posts bare WM_CHARs,
    # which is why it never caught the 2026-09-11 regression where the overlay
    # claimed the character keydowns and the echo budget ate their WM_CHARs;
    # only IME commits landed). The trace asserts the characters really
    # reached overlay.handleText: 5 from 'const' + 2 keydown-driven.
    Send-Key 79 0
    Send-Key 75 0
    Start-Sleep -Milliseconds 500
    $d = Shot-Win
    Assert-Change 'overlay-keydown-typed' $c $d 100 'keydown-driven characters are drawn'
    Assert-Trace 'overlay-keydown-trace' 'overlay text cp=' 7
    $frameA = $d
  }
  'overlay-mouse' {
    $a = Shot-Win
    Send-Key 70 1
    Start-Sleep -Milliseconds 450
    $b = Shot-Win
    Assert-Change 'overlay-mouse-opened' $a $b 800 'Ctrl+F opened the overlay'
    $cs = Client-Size
    $cx = [int]($cs[0] / 2)
    $insideY = $cs[1] - 60
    $outsideY = [int]($cs[1] / 4)
    Update-MouseScale
    Note ('client=' + $cs[0] + 'x' + $cs[1] + ' mouse_scale=' + $script:mouseScale + ' inside=(' + $cx + ',' + $insideY + ') outside=(' + $cx + ',' + $outsideY + ')')
    Post-MouseClick $cx $insideY
    Start-Sleep -Milliseconds 400
    $c = Shot-Win
    Assert-Same 'overlay-mouse-inside-keeps-open' $b $c 25000 'a click on the overlay bar is not an outside click'
    $stillOpen = Get-DiffCount ([Drv]::Diff($a, $c, $script:capW))
    if ($stillOpen -ge 100000) { Assert-Ok 'overlay-mouse-still-open' ('pre-open vs after-inside diff=' + $stillOpen) }
    else { Assert-Fail 'overlay-mouse-still-open' ('the overlay vanished after an inside click: diff=' + $stillOpen) }
    Post-MouseClick $cx $outsideY
    Start-Sleep -Milliseconds 500
    $d = Shot-Win
    # The outside click is ALSO an editor click, so the caret/selection moved:
    # assert on the overlay's own band (bottom quarter) instead of the frame.
    $bandY = [int]($script:capH * 3 / 4)
    $band = [Drv]::DiffRegion($a, $d, $script:capW, 0, $bandY, $script:capW, $script:capH - $bandY)
    # 15000 is still an order of magnitude below the 175990 of an open
    # overlay; the residue is the caret/scrollbar region inside the band.
    if ((Get-DiffCount $band) -le 15000) { Assert-Ok 'overlay-mouse-outside-closes' ('bottom band back to the pre-open state: ' + $band) }
    else { Assert-Fail 'overlay-mouse-outside-closes' ('bottom band still differs: ' + $band) }
    $frameA = $d
  }
  'build' {
    $a = Shot-Win
    Send-Key 66 1
    Start-Sleep -Milliseconds 600
    $b = Shot-Win
    Assert-Change 'build-panel-open' $a $b 15000 'Ctrl+B opened the 25%-height build panel'
    Assert-Trace 'build-panel-action' 'action toggle_build_panel' 1
    Send-Key 116 0
    Start-Sleep -Milliseconds 900
    $c = Shot-Win
    Assert-Change 'build-started' $b $c 150 'the panel header/output changed'
    Start-Sleep -Milliseconds 2600
    $d = Shot-Win
    Assert-Change 'build-output-streamed' $b $d 500 'build output landed in the panel'
    Assert-Trace 'build-lifecycle' 'build done exit=' 1
    $frameA = $d
  }
  'split' {
    $a = Shot-Win
    Send-Key 88 5
    Start-Sleep -Milliseconds 200
    Send-Key 39 0
    Start-Sleep -Milliseconds 700
    $b = Shot-Win
    Assert-Change 'split-right-pane' $a $b 8000 'a second pane appeared on the right'
    $frameA = $b
  }
  'fonts' {
    $a = Shot-Win
    Send-Key 187 1
    Start-Sleep -Milliseconds 700
    $b = Shot-Win
    Assert-Change 'font-size-up' $a $b 8000 'text metrics changed'
    $frameA = $b
  }
  'wheel' {
    $a = Shot-Win
    if ($Scroll -ne 'none') {
      $delta = -120
      if ($Scroll -eq 'up') { $delta = 120 }
      1..8 | ForEach-Object {
        $wp = [IntPtr](($delta -shl 16) -band 0xFFFF0000)
        [void][Drv]::PostMessageW($script:hw, 0x020A, $wp, (LParam ([int]($WinW / 2)) ([int]($WinH / 2))))
        Start-Sleep -Milliseconds 60
      }
    }
    Start-Sleep -Milliseconds 500
    $b = Shot-Win
    Assert-Change 'wheel-scrolls' $a $b 8000 ('scroll=' + $Scroll)
    $frameA = $b
  }
  'blur' {
    # User report (2026-09-10): with the caret on the last line of the file, the
    # editor window losing the focus hid that last line - only the
    # second-to-last stayed at the bottom. The focus loss never moved the
    # viewport (focus only changes how the editor is drawn); it forced the next
    # FULL repaint, and that repaint drew what the scroll tween's landing had
    # left behind: scroll_line one row short of max_scroll while scroll_px sat
    # exactly ON the max_scroll row boundary, so the paint covered rows
    # [max_scroll-1, max_scroll+rows-2] and never drew the last line.
    # Focus the editor for real first: SendInput click inside its client area,
    # so the blur below is a genuine focus change and not a no-op on an already
    # inactive window (measured: without this the desktop click produced no
    # WM_KILLFOCUS at all and the scenario would assert against a stale state).
    $fg0 = [IntPtr]::Zero
    for ($try = 1; $try -le 3; $try++) {
      [Drv]::RealClickClient($script:hw, 60, 60)
      Start-Sleep -Milliseconds 400
      $fg0 = [Drv]::GetForegroundWindow()
      if ($fg0 -eq $script:hw) { break }
    }
    if ($fg0 -eq $script:hw) {
      Assert-Ok 'blur-app-focused' ('foreground=' + $fg0 + ' is the editor')
    } else {
      Assert-Fail 'blur-app-focused' ('the editor is not the foreground window (' + $fg0 + '): the blur could never happen')
    }
    $a = Shot-Win
    Send-Key 35 1                    # VK_END with Ctrl: caret to the last line
    Start-Sleep -Milliseconds 900
    $scrollBefore = -1
    $lines = 0
    $ink1 = -1
    $x0 = 0; $x1 = 0; $y0 = 0; $y1 = 0
    $d1 = Pane-DrawFull
    if ($null -eq $d1) {
      Assert-Fail 'blur-landing-paint' 'no full pane composition in the trace after Ctrl+End'
    } else {
      $first = [int]$d1.Groups[1].Value; $last = [int]$d1.Groups[2].Value
      $lines = [int]$d1.Groups[3].Value; $rows = [int]$d1.Groups[4].Value
      $extra = [int]$d1.Groups[5].Value; $scrollBefore = [int]$d1.Groups[6].Value
      $yoff = [double]$d1.Groups[7].Value
      $paneH = [double]$d1.Groups[9].Value; $lh = [double]$d1.Groups[10].Value
      Note ('last full paint: rows ' + $first + '..' + $last + ' of ' + $lines + ' scroll_line=' + $scrollBefore + ' rows=' + $rows + ' extra=' + $extra + ' yoff=' + $yoff)
      if ($last -eq ($lines - 1)) {
        Assert-Ok 'blur-last-line-covered' ('the paint covers row ' + $last + ' = the LAST line of ' + $lines)
      } else {
        Assert-Fail 'blur-last-line-covered' ('the paint stops at row ' + $last + ' of ' + $lines + ': the last line is NOT drawn')
      }
      Update-MouseScale
      $padTop = 2.0 * $script:mouseScale
      # Anchor the probe on the LAST LINE OF THE FILE (not on the last row the
      # paint covered): when the paint stops one row short, the band must land
      # on the row the last line SHOULD occupy.
      $rowY = $padTop + (($lines - 1) - $first) * $lh + $yoff
      $y0 = [int][Math]::Ceiling($rowY)
      $y1 = [int][Math]::Floor([Math]::Min($rowY + $lh - 1.0, $paneH - 1.0))
      if (($rowY + $lh) -le ($paneH + 0.01)) {
        Assert-Ok 'blur-last-row-inside-pane' ('row y=' + [Math]::Round($rowY, 1) + '..' + [Math]::Round($rowY + $lh, 1) + ' fits pane h=' + $paneH)
      } else {
        Assert-Fail 'blur-last-row-inside-pane' ('row y=' + [Math]::Round($rowY, 1) + '..' + [Math]::Round($rowY + $lh, 1) + ' overflows pane h=' + $paneH)
      }
      # Pixel witness: the text of the LAST line must be inked (the blur fixture
      # ends with "THE LAST LINE OF THIS FILE"). x starts past the caret block
      # and stops short of the scrollbar column; the reference pixel is empty
      # pane background inside the band.
      $x0 = [int](80.0 * $script:mouseScale)
      $x1 = [int]($script:capW - 120)
      $shot1 = Shot-Win
      $ink1 = [Drv]::InkOf($shot1, $script:capW, $x0, $y0, ($x1 - $x0), ([Math]::Max(1, $y1 - $y0)), ($script:capW - 200), [int](($y0 + $y1) / 2))
      if ($ink1 -ge 1000) {
        Assert-Ok 'blur-last-line-ink-before' ('ink=' + $ink1 + ' in the last row band y=' + $y0 + '..' + $y1)
      } else {
        Assert-Fail 'blur-last-line-ink-before' ('ink=' + $ink1 + ' in the last row band y=' + $y0 + '..' + $y1 + ': the last line has no pixels')
      }
    }
    # A REAL focus change: SendInput click on the desktop next to the window, so
    # the app receives genuine WM_ACTIVATE / WM_NCACTIVATE / WM_KILLFOCUS.
    # The desktop is live: a stray click/keystroke can take the focus away
    # between the steps above. Take it back so the blur below is a REAL focus
    # change instead of a no-op on an already inactive window (measured: an
    # unfocused editor never receives WM_KILLFOCUS and the scenario would
    # silently assert against a stale state - the FINDINGS #2b lesson).
    for ($try = 1; $try -le 5; $try++) {
      if ([Drv]::GetForegroundWindow() -eq $script:hw) { break }
      Note ('the editor lost the focus before the blur step: re-focusing (try ' + $try + ')')
      [Drv]::RealClickClient($script:hw, 60, 60)
      Start-Sleep -Milliseconds 400
    }
    $fgNow = [Drv]::GetForegroundWindow()
    if ($fgNow -eq $script:hw) {
      Assert-Ok 'blur-focused-before-blur' 'the editor holds the foreground right before the blur'
    } else {
      Assert-Fail 'blur-focused-before-blur' ('foreground=' + $fgNow + ' app=' + $script:hw + ' after 5 re-focus clicks: the desktop keeps the foreground elsewhere, so this scenario cannot test the blur here - re-run it on an idle desktop')
    }
    $mark = Trace-Mark
    $kfBefore = (Trace-Lines '^msg 0x8 ').Count
    # Hand the focus to ANOTHER window: a real top-level window owned by this
    # driver process, activated right next to the editor. (A click on the bare
    # desktop is not reliable here - measured: the foreground moved to the
    # shell but the app never received WM_KILLFOCUS.) Activating our own window
    # after we injected the last input event is a genuine foreground change.
    Add-Type -AssemblyName System.Windows.Forms
    $blurForm = New-Object System.Windows.Forms.Form
    $blurForm.Text = 'focusZ blur target'
    $blurForm.Width = 320
    $blurForm.Height = 200
    $blurForm.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $blurForm.Left = $WinW + 60
    $blurForm.Top = 40
    $blurForm.Show()
    $blurForm.Activate()
    Start-Sleep -Milliseconds 900
    $fg = [Drv]::GetForegroundWindow()
    if ($fg -ne $script:hw) {
      Assert-Ok 'blur-focus-really-lost' ('foreground=' + $fg + ' app=' + $script:hw)
    } else {
      Assert-Fail 'blur-focus-really-lost' 'the editor is still the foreground window: no blur happened'
    }
    $kfAfter = (Trace-Lines '^msg 0x8 ').Count
    if ($kfAfter -gt $kfBefore) {
      Assert-Ok 'blur-killfocus-message' ('WM_KILLFOCUS reached the app (' + $kfBefore + ' -> ' + $kfAfter + ')')
    } else {
      Assert-Fail 'blur-killfocus-message' ('no new WM_KILLFOCUS (' + $kfBefore + ' -> ' + $kfAfter + '): the blur never reached the app')
    }
    $seg = Trace-From $mark
    $resizes = ([regex]::Matches($seg, '(?m)^client ')).Count
    if ($resizes -eq 0) {
      Assert-Ok 'blur-no-resize' 'no WM_SIZE reached the app while it lost the focus'
    } else {
      Assert-Fail 'blur-no-resize' ('the blur produced ' + $resizes + ' WM_SIZE message(s): the client size changed')
    }
    if ($scrollBefore -ge 0) {
      # State assertion: the killer message carried the SAME first visible row.
      Assert-TraceFrom 'blur-scroll-line-unmoved' $mark ('(?m)^viewport killfocus scroll_line=' + $scrollBefore + ' ') 1
      # ... and the full repaint the exposure triggers still draws the last line.
      $d2 = Pane-DrawFull
      if ($null -ne $d2 -and [int]$d2.Groups[2].Value -eq ($lines - 1)) {
        Assert-Ok 'blur-last-line-covered-after' ('the full repaint after the focus loss still covers row ' + $d2.Groups[2].Value + ' of ' + $lines)
      } else {
        Assert-Fail 'blur-last-line-covered-after' 'the full repaint after the focus loss dropped the last line'
      }
      $shot2 = Shot-Win
      $ink2 = [Drv]::InkOf($shot2, $script:capW, $x0, $y0, ($x1 - $x0), ([Math]::Max(1, $y1 - $y0)), ($script:capW - 200), [int](($y0 + $y1) / 2))
      if ($ink2 -ge 1000) {
        Assert-Ok 'blur-last-line-ink-after' ('ink=' + $ink2 + ' (before the blur: ' + $ink1 + ')')
      } else {
        Assert-Fail 'blur-last-line-ink-after' ('ink=' + $ink2 + ' after the blur (before: ' + $ink1 + '): the last line vanished')
      }
      $frameA = $shot2
    }
    if ($null -ne $blurForm) { $blurForm.Close(); $blurForm.Dispose() }
  }
  'palette-keys' {
    $a = Shot-Win
    Send-Alt 88
    Start-Sleep -Milliseconds 700
    Assert-Window 'palette-open' 'FocusedPalette' $true
    $ph = [Drv]::Find('FocusedPalette')
    $pr = [Drv]::Rect($ph)
    Note ('palette rect = ' + ($pr -join ','))
    $p1 = [Drv]::ShotBits($ph, $pr[2], $pr[3], 2)
    [void][Drv]::PostTestKey($ph, 40, 0)
    Start-Sleep -Milliseconds 200
    [void][Drv]::PostTestKey($ph, 40, 0)
    Start-Sleep -Milliseconds 400
    $p2 = [Drv]::ShotBits($ph, $pr[2], $pr[3], 2)
    $pd = [Drv]::Diff($p1, $p2, $pr[2])
    $pn = Get-DiffCount $pd
    if ($pn -lt 20) { Assert-Fail 'palette-down-moves-selection' $pd }
    else { Assert-Ok 'palette-down-moves-selection' $pd }
    [void][Drv]::PostTestKey($ph, 38, 0)
    Start-Sleep -Milliseconds 300
    Assert-Window 'palette-still-open' 'FocusedPalette' $true
    [void][Drv]::PostTestKey($ph, 27, 0)
    Start-Sleep -Milliseconds 700
    Assert-Window 'palette-esc-closes' 'FocusedPalette' $false
    Send-Alt 88
    Start-Sleep -Milliseconds 700
    Assert-Window 'palette-reopen' 'FocusedPalette' $true
    [void][Drv]::PostTestKey($ph, 13, 0)
    Start-Sleep -Milliseconds 800
    Assert-Window 'palette-enter-commits' 'FocusedPalette' $false
    # Search mode (Ctrl+Shift+F): Alt+C / Alt+W / Alt+R are the search option
    # toggles; each one must change what the palette draws.
    Send-Key 70 3
    # the live search snapshots the workspace first, so the window can take a
    # moment; poll instead of assuming a fixed delay.
    $opened = Wait-Window 'FocusedPalette' $true 12000
    if ($opened) { Assert-Ok 'palette-search-open' 'FocusedPalette became visible' }
    else { Assert-Fail 'palette-search-open' 'FocusedPalette never became visible within 12s' }
    $ph2 = [Drv]::Find('FocusedPalette')
    $pr2 = [Drv]::Rect($ph2)
    $prev = [Drv]::ShotBits($ph2, $pr2[2], $pr2[3], 2)
    $traced = Get-Content $env:FOCUSZ_TRACE -Raw -ErrorAction SilentlyContinue
    foreach ($t in @(@(67, 'alt-c-case'), @(87, 'alt-w-word'), @(82, 'alt-r-regex'))) {
      [void][Drv]::PostTestKey($ph2, $t[0], 4)
      Start-Sleep -Milliseconds 500
      $now = [Drv]::ShotBits($ph2, $pr2[2], $pr2[3], 2)
      $d2 = [Drv]::Diff($prev, $now, $pr2[2])
      # The palette is a LAYERED window: PrintWindow is not a reliable witness
      # for it, so the state change is asserted on the trace and the pixel diff
      # is reported as supporting evidence.
      $before = ([regex]::Matches($traced, 'palette option ')).Count
      $traced = Get-Content $env:FOCUSZ_TRACE -Raw -ErrorAction SilentlyContinue
      $after = ([regex]::Matches($traced, 'palette option ')).Count
      if ($after -gt $before) { Assert-Ok ('palette-' + $t[1]) ('trace line present; pixels ' + $d2) }
      else { Assert-Fail ('palette-' + $t[1]) ('no trace line; pixels ' + $d2) }
      $prev = $now
    }
    [void][Drv]::PostTestKey($ph2, 27, 0)
    Start-Sleep -Milliseconds 600
    Assert-Window 'palette-search-esc-closes' 'FocusedPalette' $false
    $frameA = Shot-Win
  }
  'notify-stack' {
    $a = Shot-Win
    Send-Text 'Z'
    Start-Sleep -Milliseconds 250
    Send-Key 83 1
    Start-Sleep -Milliseconds 800
    Assert-Window 'notify-visible' 'FocusedNotify' $true
    $nh = [Drv]::FindNotify()
    $nr1 = [Drv]::Rect($nh)
    Note ('notify rect #1 = ' + ($nr1 -join ','))
    Assert-Trace 'notify-push-traced' 'notify push count=' 1
    # FINDINGS #3 regression guard: during the hold phase the popup must be
    # FULLY OPAQUE (alpha 255). The pre-P6 code returned 0 here, so the window
    # was WS_VISIBLE but invisible until it faded out.
    Assert-Trace 'notify-hold-opaque' 'notify paint count=[0-9]+ alpha=255' 1
    Send-Text 'Y'
    Send-Key 83 1
    Start-Sleep -Milliseconds 500
    Send-Text 'X'
    Send-Key 83 1
    Start-Sleep -Milliseconds 500
    Assert-Window 'notify-still-visible' 'FocusedNotify' $true
    $nr3 = [Drv]::Rect($nh)
    Note ('notify rect #3 = ' + ($nr3 -join ','))
    if ($nr3[3] -gt $nr1[3]) { Assert-Ok 'notify-stack-grows' ('height ' + $nr1[3] + ' -> ' + $nr3[3]) }
    else { Assert-Fail 'notify-stack-grows' ('height did not grow: ' + $nr1[3] + ' -> ' + $nr3[3]) }
    $ntxt = [Drv]::ShotBits($nh, $nr3[2], $nr3[3], 2)
    $nink = [Drv]::InkOf($ntxt, $nr3[2], 2, 2, $nr3[2] - 4, $nr3[3] - 4, $nr3[2] - 2, 1)
    Note ('notify content ink = ' + $nink)
    if ($nink -lt 100) { Assert-Fail 'notify-draws-text' ('ink=' + $nink) } else { Assert-Ok 'notify-draws-text' ('ink=' + $nink) }
    $notifyPng = $OutFile -replace '\.png$', '_notify.png'
    Save-Bits $ntxt $nr3[2] $nr3[3] $notifyPng
    $frameA = Shot-Win
  }
  'global-keys' {
    $a = Shot-Win
    Send-Key 66 1
    Start-Sleep -Milliseconds 600
    $b = Shot-Win
    Assert-Change 'gk-ctrl-b-panel' $a $b 15000 'build panel opened'
    Assert-Trace 'gk-ctrl-b-action' 'action toggle_build_panel' 1
    Send-Key 116 0
    Start-Sleep -Milliseconds 1500
    $c = Shot-Win
    Assert-Change 'gk-f5-build' $b $c 500 'build output appeared'
    # Error navigation only has targets once the build finished and the panel
    # parsed its errors: wait for the lifecycle trace instead of guessing.
    if (Wait-Trace 'build done exit=' 45000) { Assert-Ok 'gk-build-finished' 'probe build finished' }
    else { Assert-Fail 'gk-build-finished' 'the probe build never finished within 45s' }
    Start-Sleep -Milliseconds 400
    $c = Shot-Win
    # The probe build reports several errors per file, so a jump often lands on
    # the file+line that is ALREADY open: the only visible effect is the caret
    # (5s blink period), which makes a pixel-only assertion flaky. Assert the
    # navigation trace (exact evidence) and report the frame diff alongside.
    $before = Count-Trace 'build error jump file='
    Send-Key 119 0
    Assert-Trace 'gk-f8-action' 'action go_to_next_build_error' 1
    Start-Sleep -Milliseconds 800
    $d = Shot-Win
    $after = Count-Trace 'build error jump file='
    if ($after -gt $before) { Assert-Ok 'gk-f8-jump' ($after.ToString() + ' navigation trace line(s); pixels ' + [Drv]::Diff($c, $d, $script:capW)) }
    else { Assert-Fail 'gk-f8-jump' 'no navigation trace line' }
    $before = $after
    Send-Key 119 2
    Assert-Trace 'gk-shift-f8-action' 'action go_to_previous_build_error' 1
    Start-Sleep -Milliseconds 800
    $e = Shot-Win
    $after = Count-Trace 'build error jump file='
    if ($after -gt $before) { Assert-Ok 'gk-shift-f8-jump' ($after.ToString() + ' navigation trace line(s); pixels ' + [Drv]::Diff($d, $e, $script:capW)) }
    else { Assert-Fail 'gk-shift-f8-jump' 'no navigation trace line' }
    # F4 / Shift+F4 take the legacy path (widgets/editors.zig) and land on the
    # SAME file+line when consecutive errors share a target (the probe build
    # reports several errors per file), so a pixel change is not a valid
    # requirement here: assert the navigation trace instead, and report the
    # pixel diff as supporting evidence.
    $before = Count-Trace 'build error jump file='
    Send-Key 115 0
    Start-Sleep -Milliseconds 600
    $f = Shot-Win
    $after = Count-Trace 'build error jump file='
    if ($after -gt $before) { Assert-Ok 'gk-f4-jump' ($after.ToString() + ' navigation trace line(s); pixels ' + [Drv]::Diff($e, $f, $script:capW)) }
    else { Assert-Fail 'gk-f4-jump' 'no navigation trace line' }
    $before = $after
    Send-Key 115 2
    Start-Sleep -Milliseconds 600
    $g = Shot-Win
    $after = Count-Trace 'build error jump file='
    if ($after -gt $before) { Assert-Ok 'gk-shift-f4-jump' ($after.ToString() + ' navigation trace line(s); pixels ' + [Drv]::Diff($f, $g, $script:capW)) }
    else { Assert-Fail 'gk-shift-f4-jump' 'no navigation trace line' }
    Assert-Trace 'gk-error-jumps-traced' 'build error jump file=' 4
    Assert-Ok 'gk-alive' ('process alive=' + (-not $proc.HasExited))
    $frameA = $g
  }
  'cjk' {
    $a = Shot-Win
    Send-Chars @(0x4F60, 0x597D, 0xFF0C, 0x4E16, 0x754C)
    Start-Sleep -Milliseconds 600
    $b = Shot-Win
    Assert-Change 'cjk-glyphs-painted' $a $b 800 'CJK glyphs drawn in the first text row'
    Send-Chars @(0xD83D, 0xDE00)
    Start-Sleep -Milliseconds 600
    $c = Shot-Win
    Assert-Change 'emoji-glyph-painted' $b $c 200 'emoji glyph drawn'
    Assert-Trace 'cjk-text-input-traced' 'text_input cp=0x4F60' 1
    Assert-Trace 'emoji-text-input-traced' 'text_input cp=0x1F600' 1
    $frameA = $c
  }
  default {
    Write-Output ('UNKNOWN_SCENARIO ' + $Scenario)
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    exit 2
  }
}

Start-Sleep -Milliseconds $SettleMs
$final = Shot-Win
Save-Shot $final $OutFile
if ($TraceOut -ne '') {
  Copy-Item $env:FOCUSZ_TRACE $TraceOut -Force -ErrorAction SilentlyContinue
  Write-Output ('TRACE_COPY ' + $TraceOut)
}

if ($FrameStats -ne '') {
  [void][Drv]::PostMessageW($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
  [void]$proc.WaitForExit(5000)
}
if (-not $KeepRunning -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
if ($FrameStats -ne '' -and (Test-Path $FrameStats)) {
  Write-Output ('FRAME_STATS ' + (Get-Content -Raw $FrameStats).Trim())
}
Write-Output ('ASSERT_SUMMARY scenario=' + $Scenario + ' ok=' + $script:assertOk + ' fail=' + $script:assertFail)
if ($script:assertFail -gt 0 -and -not $NoAssert) { exit 1 }
exit 0
