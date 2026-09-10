param([string]$Scenario = 'smoke', [string]$File = '_t.txt', [string]$OutDir = 'D:\code\awesome-editor\focusZ\tools')
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Drawing
$cs = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '_drive_cs.cs')
if (-not ('Drv' -as [type])) { Add-Type -TypeDefinition $cs }
[void][Drv]::SetProcessDPIAware()

function Get-H { $h = [Drv]::Find('FocusedEditorZig'); if ($h -eq [IntPtr]::Zero) { throw 'window not found' }; return $h }
function Crop([string]$name, [int]$cx, [int]$cy, [int]$cw, [int]$ch) {
  $h = Get-H
  $r = [Drv]::Rect($h)
  $bmp = New-Object System.Drawing.Bitmap($cw, $ch)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($r[0] + $cx, $r[1] + $cy, 0, 0, $bmp.Size)
  $path = Join-Path $OutDir ($name + '.png')
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
  Write-Output ('CROP ' + $name + ' ' + $cw + 'x' + $ch)
}
function StatusBar([string]$name) {
  $h = Get-H
  $r = [Drv]::Rect($h)
  Crop $name 20 ($r[3] - 84) 900 64
}
function Shot([string]$name) {
  $h = Get-H
  $r = [Drv]::Rect($h)
  $bmp = New-Object System.Drawing.Bitmap($r[2], $r[3])
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($r[0], $r[1], 0, 0, $bmp.Size)
  $path = Join-Path $OutDir ($name + '.png')
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
  Write-Output ('SHOT ' + $name + ' ' + $r[2] + 'x' + $r[3])
}
function TypeTxt([string]$s) { $h = Get-H; [Drv]::Text($h, $s); Start-Sleep -Milliseconds 120 }
function PressKey([int]$vk, [switch]$C, [switch]$S) { $h = Get-H; [Drv]::Key($h, $vk, [bool]$C, [bool]$S); Start-Sleep -Milliseconds 120 }
function Mods([switch]$C, [switch]$S, [switch]$A, [switch]$Up) { [Drv]::Mods([bool]$C, [bool]$S, [bool]$A, -not [bool]$Up) }
function Tap([int]$vk) { $h = Get-H; [Drv]::Tap($h, $vk) }
function ClickAt([int]$x, [int]$y, [switch]$D) { $h = Get-H; [Drv]::ClickAt($h, $x, $y, [bool]$D); Start-Sleep -Milliseconds 150 }
function Wheel([int]$delta, [int]$times) { $h = Get-H; 1..$times | ForEach-Object { [Drv]::Wheel($h, $delta, 900, 700); Start-Sleep -Milliseconds 60 } }
function Title { $h = Get-H; return [Drv]::Title($h) }

Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300
$env:FOCUSZ_TRACE = Join-Path $OutDir 'trace.txt'
Remove-Item $env:FOCUSZ_TRACE -ErrorAction SilentlyContinue
$proc = Start-Process -FilePath (Join-Path (Split-Path $PSScriptRoot -Parent) 'zig-out\bin\focusZ.exe') -ArgumentList $File -PassThru
Start-Sleep -Seconds 3
Write-Output ("PID=" + $proc.Id + " TITLE=[" + (Title) + "]")

switch ($Scenario) {
  'smoke' { Shot 'r_smoke' }
  'probe' {
    StatusBar 'r_probe_status0'
    PressKey 35
    StatusBar 'r_probe_status_end'
    PressKey 36
    StatusBar 'r_probe_status_home'
    Shot 'r_probe_full'
  }

  'typing' {
    StatusBar 'r_type_0'
    TypeTxt 'HELLO'
    StatusBar 'r_type_typed'
    Write-Output ("TITLE_TYPED=[" + (Title) + "]")
    PressKey 8 -C
    PressKey 8 -C
    PressKey 8 -C
    PressKey 8 -C
    PressKey 8 -C
    StatusBar 'r_type_undone'
    Write-Output ("TITLE_UNDONE=[" + (Title) + "]")
    Shot 'r_type_full'
  }
  'jumpend' {
    StatusBar 'r_je_0'
    PressKey 35 -C
    Start-Sleep -Milliseconds 400
    StatusBar 'r_je_ctrlend'
    Shot 'r_je_full'
    PressKey 35 -C -S
    Start-Sleep -Milliseconds 400
    StatusBar 'r_je_shiftctrlend'
  }
  'cursor' {
    StatusBar 'r_cur_0'
    PressKey 35
    StatusBar 'r_cur_end'
    PressKey 40 -C
    StatusBar 'r_cur_ctrlend'
    Shot 'r_cur_ctrlend_full'
    PressKey 33
    PressKey 33
    PressKey 33
    StatusBar 'r_cur_pgup'
    PressKey 36 -C
    StatusBar 'r_cur_ctrlhome'
  }
  'where' {
    $h2 = Get-H
    $r2 = [Drv]::Rect($h2)
    Write-Output ('WINRECT ' + ($r2 -join ','))
    Shot 'r_where_full'
  }
  'wheel' {
    StatusBar 'r_wh_0'
    Wheel -120 12
    Start-Sleep -Milliseconds 700
    StatusBar 'r_wh_down'
    Shot 'r_wh_down_full'
    Wheel 120 12
    Start-Sleep -Milliseconds 700
    StatusBar 'r_wh_up'
    Shot 'r_wh_up_full'
  }
  'notifyearly' {
    TypeTxt 'Z'
    Start-Sleep -Milliseconds 200
    PressKey 83 -C
    Start-Sleep -Milliseconds 900
    $nh = [Drv]::FindNotify()
    if ($nh -ne [IntPtr]::Zero -and [Drv]::IsVisible($nh)) {
      $nr = [Drv]::Rect($nh)
      $nb = New-Object System.Drawing.Bitmap(($nr[2] + 60), ($nr[3] + 60))
      $ng = [System.Drawing.Graphics]::FromImage($nb)
      $ng.CopyFromScreen(($nr[0] - 30), ($nr[1] - 30), 0, 0, $nb.Size)
      $nb.Save((Join-Path $OutDir '_notify.png'), [System.Drawing.Imaging.ImageFormat]::Png)
      $ng.Dispose(); $nb.Dispose()
      Write-Output ('EARLYSHOT ' + $nr[2] + 'x' + $nr[3] + ' at ' + $nr[0] + ',' + $nr[1])
    } else { Write-Output 'EARLYSHOT: not visible' }
  }
  'notifywin' {
    Shot 'r_nw_editor'
    TypeTxt 'Z'
    Start-Sleep -Milliseconds 300
    PressKey 83 -C
    Start-Sleep -Seconds 2
    Write-Output ('NOTIFYDETAIL: ' + [Drv]::DumpWindows())
    Shot 'r_nw_after'
  }
  'notify' {
    TypeTxt 'Z'
    Start-Sleep -Milliseconds 300
    PressKey 83 -C
    Start-Sleep -Seconds 2
    $nh = [Drv]::FindNotify()
    if ($nh -ne [IntPtr]::Zero -and [Drv]::IsVisible($nh)) {
      $nr = [Drv]::Rect($nh)
      $cw2 = [Math]::Min($nr[2] + 40, 700); $ch2 = [Math]::Min($nr[3] + 40, 300)
      $nb = New-Object System.Drawing.Bitmap($cw2, $ch2)
      $ng = [System.Drawing.Graphics]::FromImage($nb)
      $ng.CopyFromScreen($nr[0] - 20, $nr[1] - 20, 0, 0, $nb.Size)
      $nb.Save((Join-Path $OutDir '_notify.png'), [System.Drawing.Imaging.ImageFormat]::Png)
      $ng.Dispose(); $nb.Dispose()
      Write-Output ('NOTIFYSHOT ' + $nr[2] + 'x' + $nr[3])
    } else { Write-Output 'NOTIFYSHOT: notify not visible' }
  }
  'palette' {
    Write-Output ('WINDOWS_BEFORE: ' + [Drv]::DumpWindows())
    Mods -A
    Tap 88
    Start-Sleep -Milliseconds 600
    Mods -A -Up
    Write-Output ('WINDOWS_AFTER_ALTX: ' + [Drv]::DumpWindows())
    Shot 'r_pal_full'
    Start-Sleep -Milliseconds 500
    $ph = [Drv]::FindPalette()
    if ($ph -ne [IntPtr]::Zero -and [Drv]::IsVisible($ph)) {
      $pr = [Drv]::Rect($ph)
      $pb = New-Object System.Drawing.Bitmap($pr[2], $pr[3])
      $pg = [System.Drawing.Graphics]::FromImage($pb)
      $pg.CopyFromScreen($pr[0], $pr[1], 0, 0, $pb.Size)
      $pb.Save((Join-Path $OutDir '_palwin.png'), [System.Drawing.Imaging.ImageFormat]::Png)
      $pg.Dispose(); $pb.Dispose()
      Write-Output ('PALSHOT ' + $pr[2] + 'x' + $pr[3] + ' at ' + $pr[0] + ',' + $pr[1])
    } else { Write-Output 'PALSHOT: palette not visible' }
  }
  'splitprobe' {
    StatusBar 'r_spp_0'
    Mods -C -A
    Tap 88
    StatusBar 'r_spp_chord_armed'
    Tap 39
    StatusBar 'r_spp_mid'
    Mods -C -A -Up
    Start-Sleep -Milliseconds 600
    StatusBar 'r_spp_after'
    Shot 'r_spp_full'
  }
  'split' {
    Shot 'r_sp_one'
    Mods -C -A
    Tap 88
    Tap 39
    Mods -C -A -Up
    Start-Sleep -Milliseconds 500
    Shot 'r_sp_right'
    StatusBar 'r_sp_right_status'
    Mods -C -A
    Tap 88
    Tap 40
    Mods -C -A -Up
    Start-Sleep -Milliseconds 500
    Shot 'r_sp_bottom'
    Mods -C -A -S
    Tap 37
    Mods -C -A -S -Up
    Start-Sleep -Milliseconds 400
    StatusBar 'r_sp_switched'
    Mods -C -A
    Tap 87
    Tap 39
    Mods -C -A -Up
    Start-Sleep -Milliseconds 500
    Shot 'r_sp_closed'
  }
  'overlay' {
    PressKey 70 -C
    Start-Sleep -Milliseconds 500
    Shot 'r_ov_find'
    TypeTxt 'const'
    Start-Sleep -Milliseconds 600
    Shot 'r_ov_find_typed'
    PressKey 27
    Start-Sleep -Milliseconds 300
    PressKey 72 -C
    Start-Sleep -Milliseconds 500
    Shot 'r_ov_replace'
    PressKey 27
  }
  'build' {
    PressKey 66 -C
    Start-Sleep -Milliseconds 500
    Shot 'r_bd_open'
    PressKey 116
    Start-Sleep -Seconds 2
    Shot 'r_bd_built'
  }
  'fonts' {
    Shot 'r_fn_before'
    PressKey 187 -C
    PressKey 187 -C
    PressKey 187 -C
    Start-Sleep -Milliseconds 400
    Shot 'r_fn_bigger'
    PressKey 48 -C
    Start-Sleep -Milliseconds 400
    Shot 'r_fn_reset'
  }
}

Start-Sleep -Milliseconds 300
Write-Output '--- trace ---'
Get-Content $env:FOCUSZ_TRACE -ErrorAction SilentlyContinue | Select-Object -First 8
if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }