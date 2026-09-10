# Live repro: caret on the last line, wheel one notch up (caret row cut at
# the bottom), Ctrl+C — the view must NOT move. Compares full-window shots.
param([string]$File = '_t.txt', [string]$OutDir = 'D:\code\awesome-editor\focusZ\tools')
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Drawing
$cs = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '_drive_cs.cs')
if (-not ('Drv' -as [type])) { Add-Type -TypeDefinition $cs }
[void][Drv]::SetProcessDPIAware()
function Get-H { $h = [Drv]::Find('FocusedEditorZig'); if ($h -eq [IntPtr]::Zero) { throw 'window not found' }; return $h }
function Shot([string]$name) {
  $h = Get-H; $r = [Drv]::Rect($h)
  $bmp = New-Object System.Drawing.Bitmap($r[2], $r[3])
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($r[0], $r[1], 0, 0, $bmp.Size)
  $bmp.Save((Join-Path $OutDir ($name + '.png')), [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose(); Write-Output ('SHOT ' + $name)
}

Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300
$proc = Start-Process -FilePath (Join-Path (Split-Path $PSScriptRoot -Parent) 'zig-out\bin\focusZ.exe') -ArgumentList $File -PassThru
Start-Sleep -Seconds 3
try {
  [Drv]::Key((Get-H), 0x23, $true, $false)   # Ctrl+End: caret to the last line
  Start-Sleep -Milliseconds 600
  [Drv]::Wheel((Get-H), -1, 900, 700)               # one notch up: caret row cut at the bottom
  Start-Sleep -Milliseconds 1500             # let the tween land
  [Drv]::Key((Get-H), 0x26, $false, $false)  # Up: caret onto 'row 80' (non-empty)
  Start-Sleep -Milliseconds 500
  Set-Clipboard -Value 'x'                   # marker: must be REPLACED by the line copy
  Shot 'r_cj_before_copy'
  [Drv]::Key((Get-H), 0x43, $true, $false)   # Ctrl+C (no selection -> whole line)
  Start-Sleep -Milliseconds 800
  Shot 'r_cj_after_copy'
  Write-Output ("CLIPBOARD=[" + (Get-Clipboard -Raw) + "]")
} finally {
  Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
}
