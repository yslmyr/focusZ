Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class PRX2 {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern void SetCursorPos(int x, int y);
}
"@
[void][PRX2]::SetProcessDPIAware()
# cursor ~60px left of the scrollbar column (screen x=2820) at mid-pane y=800 -> distance < 190 -> fade-in
[PRX2]::SetCursorPos(2760, 750)
Start-Sleep -Milliseconds 150
[PRX2]::SetCursorPos(2820, 800)
Start-Sleep -Milliseconds 500
$bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]200, [int]500)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen(2680, 500, 0, 0, $bmp.Size)
$bmp.Save('D:\code\awesome-editor\focusZ\tools\prx2.bmp', [System.Drawing.Imaging.ImageFormat]::Bmp)
$g.Dispose(); $bmp.Dispose()
Write-Output "ok"