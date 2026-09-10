Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class PRX {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern void SetCursorPos(int x, int y);
}
"@
[void][PRX]::SetProcessDPIAware()
# cursor ~85px from the scrollbar area -> proximity ~0.55
[PRX]::SetCursorPos(1900, 700)
Start-Sleep -Milliseconds 400
$bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]300, [int]900)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen(1700, 60, 0, 0, $bmp.Size)
$bmp.Save('D:\code\awesome-editor\focusZ\tools\prox.bmp', [System.Drawing.Imaging.ImageFormat]::Bmp)
$g.Dispose(); $bmp.Dispose()
# cursor far away -> wait for fade out
[PRX]::SetCursorPos(600, 700)
Start-Sleep -Milliseconds 900
$bmp2 = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]300, [int]900)
$g2 = [System.Drawing.Graphics]::FromImage($bmp2)
$g2.CopyFromScreen(1700, 60, 0, 0, $bmp2.Size)
$bmp2.Save('D:\code\awesome-editor\focusZ\tools\far.bmp', [System.Drawing.Imaging.ImageFormat]::Bmp)
$g2.Dispose(); $bmp2.Dispose()
Write-Output "ok"