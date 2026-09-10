# Live paste check: put text on the clipboard, open Ctrl+F, inject Ctrl+V,
# crop the overlay bar; then Ctrl+Shift+F (palette search) + Ctrl+V, shot.
param([string]$File = '_t.txt', [string]$OutDir = 'D:\code\awesome-editor\focusZ\tools')
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Drawing
$cs = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '_drive_cs.cs')
if (-not ('Drv' -as [type])) { Add-Type -TypeDefinition $cs }
[void][Drv]::SetProcessDPIAware()
function Get-H { $h = [Drv]::Find('FocusedEditorZig'); if ($h -eq [IntPtr]::Zero) { throw 'window not found' }; return $h }
function Crop([string]$name, [int]$cx, [int]$cy, [int]$cw, [int]$ch) {
  $h = Get-H; $r = [Drv]::Rect($h)
  $bmp = New-Object System.Drawing.Bitmap($cw, $ch)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($r[0] + $cx, $r[1] + $cy, 0, 0, $bmp.Size)
  $bmp.Save((Join-Path $OutDir ($name + '.png')), [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose(); Write-Output ('CROP ' + $name)
}

Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300
$proc = Start-Process -FilePath (Join-Path (Split-Path $PSScriptRoot -Parent) 'zig-out\bin\focusZ.exe') -ArgumentList $File -PassThru
Start-Sleep -Seconds 3
try {
  # --- Ctrl+F overlay ---
  Set-Clipboard -Value 'const'
  Start-Sleep -Milliseconds 200
  [Drv]::Key((Get-H), 0x46, $true, $false)   # Ctrl+F
  Start-Sleep -Milliseconds 400
  [Drv]::Key((Get-H), 0x56, $true, $false)   # Ctrl+V
  Start-Sleep -Milliseconds 400
  $h = Get-H; $r = [Drv]::Rect($h)
  Crop 'r_paste_find' 20 ($r[3] - 200) 900 120
  [Drv]::Tap((Get-H), 0x1B)                  # Esc
  Start-Sleep -Milliseconds 300

  # --- Ctrl+Shift+F palette search window ---
  Set-Clipboard -Value 'fn'
  Start-Sleep -Milliseconds 200
  [Drv]::Key((Get-H), 0x46, $true, $true)    # Ctrl+Shift+F
  Start-Sleep -Milliseconds 700
  $ph = [Drv]::Find('FocusedPalette')
  Write-Output ("palette hwnd=" + $ph)
  if ($ph -ne [IntPtr]::Zero) {
    [Drv]::Key($ph, 0x56, $true, $false)     # Ctrl+V into palette
    Start-Sleep -Milliseconds 600
    $pr = [Drv]::Rect($ph)
    $bmp = New-Object System.Drawing.Bitmap($pr[2], $pr[3])
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($pr[0], $pr[1], 0, 0, $bmp.Size)
    $bmp.Save((Join-Path $OutDir 'r_paste_search.png'), [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose(); Write-Output 'CROP r_paste_search'
    [Drv]::Tap($ph, 0x1B)
  }
} finally {
  Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
}
