param([string]$Out = 'D:\code\awesome-editor\focusZ\tools\_reg.png', [int]$X = -1, [int]$Y = -1, [int]$W = -1, [int]$H = -1)
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Drawing
if ($X -lt 0) {
  $cs = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '_drive_cs.txt')
  if (-not ('Drv' -as [type])) { Add-Type -TypeDefinition $cs }
  $h = [Drv]::Find('FocusedEditorZig')
  if ($h -eq [IntPtr]::Zero) { Write-Output 'WINDOW_NOT_FOUND'; exit 1 }
  $r = [Drv]::Rect($h)
  $X = $r[0]; $Y = $r[1]; $W = $r[2]; $H = $r[3]
}
$bmp = New-Object System.Drawing.Bitmap($W, $H)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($X, $Y, 0, 0, $bmp.Size)
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
Write-Output "CAPTURED $Out $W x $H"
