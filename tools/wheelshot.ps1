Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class TW {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  public static IntPtr Found = IntPtr.Zero;
  public static bool Cb(IntPtr h, IntPtr l) {
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString().Contains("Focused (Zig + GDI+)")) { Found = h; return false; }
    return true;
  }
  public static string Rect() {
    Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    RECT r; GetWindowRect(Found, out r);
    return r.L + "," + r.T + "," + r.R + "," + r.B;
  }
  public static void Wheel2() {
    Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    IntPtr wp = (IntPtr)((long)0x00FF000000 + 0xFF88);
    SendMessageW(Found, 0x020A, wp, IntPtr.Zero);
  }
}
"@
[void][TW]::SetProcessDPIAware()
$rect = [TW]::Rect()
Write-Host ("rect=" + $rect)
[TW]::Wheel2()
Start-Sleep -Milliseconds 150
# capture a 300x900 strip at the right edge of the app window (x = 2000-300..2000, y=60..960)
$bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]300, [int]900)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen(1700, 60, 0, 0, $bmp.Size)
$bmp.Save('D:\code\awesome-editor\focusZ\tools\w150.bmp', [System.Drawing.Imaging.ImageFormat]::Bmp)
$g.Dispose(); $bmp.Dispose()
Start-Sleep -Milliseconds 500
$bmp2 = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]300, [int]900)
$g2 = [System.Drawing.Graphics]::FromImage($bmp2)
$g2.CopyFromScreen(1700, 60, 0, 0, $bmp2.Size)
$bmp2.Save('D:\code\awesome-editor\focusZ\tools\w650.bmp', [System.Drawing.Imaging.ImageFormat]::Bmp)
$g2.Dispose(); $bmp2.Dispose()
Start-Sleep -Milliseconds 1100
$bmp3 = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]300, [int]900)
$g3 = [System.Drawing.Graphics]::FromImage($bmp3)
$g3.CopyFromScreen(1700, 60, 0, 0, $bmp3.Size)
$bmp3.Save('D:\code\awesome-editor\focusZ\tools\w1750.bmp', [System.Drawing.Imaging.ImageFormat]::Bmp)
$g3.Dispose(); $bmp3.Dispose()
Start-Sleep -Milliseconds 1600
$bmp4 = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]300, [int]900)
$g4 = [System.Drawing.Graphics]::FromImage($bmp4)
$g4.CopyFromScreen(1700, 60, 0, 0, $bmp4.Size)
$bmp4.Save('D:\code\awesome-editor\focusZ\tools\w3350.bmp', [System.Drawing.Imaging.ImageFormat]::Bmp)
$g4.Dispose(); $bmp4.Dispose()
Write-Output "done"