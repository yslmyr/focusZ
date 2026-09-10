Add-Type -AssemblyName System.Drawing
foreach ($f in 'k0','k200','k250') {
  $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]1000, [int]900)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen(60, 60, 0, 0, $bmp.Size)
  $bmp.Save('D:\code\awesome-editor\focusZ\tools\' + $f + '.png', [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
}
Write-Output "ok"