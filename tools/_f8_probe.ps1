param([string]$OutDir = 'D:\code\awesome-editor\focusZ\tools\baseline')
# P0b 证据脚本：确认 F8 的实机行为（跳下一个构建错误 vs 切换构建面板可见性）
# 结论用于裁定 keymap.zig:327 与 main.zig:726-732 谁是死代码。
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Drawing
$cs = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '_drive_cs.cs')
if (-not ('Drv' -as [type])) { Add-Type -TypeDefinition $cs }
[void][Drv]::SetProcessDPIAware()

Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300
$root = Split-Path $PSScriptRoot -Parent
$proc = Start-Process -FilePath (Join-Path $root 'zig-out\bin\focusZ.exe') -ArgumentList '_t.txt' -PassThru
Start-Sleep -Seconds 3
$h = [Drv]::Find('FocusedEditorZig')
if ($h -eq [IntPtr]::Zero) { Write-Output 'WINDOW_NOT_FOUND'; exit 1 }

function Shot([string]$name) {
  $r = [Drv]::Rect($h)
  $bmp = New-Object System.Drawing.Bitmap($r[2], $r[3])
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($r[0], $r[1], 0, 0, $bmp.Size)
  $p = Join-Path $OutDir ($name + '.png')
  $bmp.Save($p, [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
  Write-Output ('SHOT ' + $name)
}

Shot 'f8_0_start'
# 1) Ctrl+B 打开构建面板
[Drv]::Key($h, 66, $true, $false)
Start-Sleep -Milliseconds 800
Shot 'f8_1_panel_open'
$t1 = [Drv]::Title($h)

# 2) 按 F8（VK_F8 = 0x77 = 119），无修饰键
[Drv]::Tap($h, 119)
Start-Sleep -Milliseconds 800
Shot 'f8_2_after_f8'
$t2 = [Drv]::Title($h)

# 3) 再按一次 F8
[Drv]::Tap($h, 119)
Start-Sleep -Milliseconds 800
Shot 'f8_3_after_f8_twice'
$t3 = [Drv]::Title($h)

Write-Output ("TITLE_OPEN=[" + $t1 + "]")
Write-Output ("TITLE_AFTER_F8=[" + $t2 + "]")
Write-Output ("TITLE_AFTER_F8x2=[" + $t3 + "]")
Write-Output ('WINDOWS=' + [Drv]::DumpWindows())
if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
