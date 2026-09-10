Add-Type -AssemblyName System.Drawing
foreach ($f in 'pg0','pg40','pg90','pg210') {
  $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]320, [int]700)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen(60, 60, 0, 0, $bmp.Size)
  $bmp.Save('D:\code\awesome-editor\focusZ\tools\' + $f + '.png', [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
}
Write-Output "ok"