param([string]$Out = "D:\code\awesome-editor\focusZ\tools\pal_shot.png")
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class PK {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  public struct RECT { public int L, T, R, B; }
}
"@
[PK]::SetProcessDPIAware() | Out-Null

$p = Start-Process -PassThru -FilePath "D:\code\awesome-editor\focusZ\focusZ.exe" -ArgumentList "--theme","themes/basic-light.focus-theme" -WorkingDirectory "D:\code\awesome-editor\focusZ"
Start-Sleep -Milliseconds 2000
$p.Refresh()
$h = $p.MainWindowHandle
[PK]::SetForegroundWindow($h) | Out-Null
Start-Sleep -Milliseconds 400
$ws = New-Object -ComObject WScript.Shell
$ws.SendKeys("%x")
Start-Sleep -Milliseconds 1000

$r = New-Object PK+RECT
[PK]::GetWindowRect($h, [ref]$r) | Out-Null
$x = [Math]::Max(0, $r.L - 60); $y = [Math]::Max(0, $r.T - 10)
$wd = [Math]::Min([System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width - $x, ($r.R - $r.L) + 120)
$ht = [Math]::Min([System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Height - $y, ($r.B - $r.T))
$bmp = New-Object System.Drawing.Bitmap($wd, $ht)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($x, $y, 0, 0, (New-Object System.Drawing.Size($wd, $ht)))
$g.Dispose()
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
Stop-Process -Id $p.Id -Force
Write-Output "saved $Out (${wd}x${ht})"
