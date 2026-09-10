Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class PG {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  public static IntPtr Found = IntPtr.Zero;
  public static bool Cb(IntPtr h, IntPtr l) {
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString().Contains("Focused (Zig + GDI+)")) { Found = h; return false; }
    return true;
  }
  public static void Key(uint vk) {
    Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    SendMessageW(Found, 0x0100, (IntPtr)vk, IntPtr.Zero); // WM_KEYDOWN
    SendMessageW(Found, 0x0101, (IntPtr)vk, IntPtr.Zero); // WM_KEYUP
  }
}
"@
[void][PG]::SetProcessDPIAware()
function Cap($file) {
  $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]1000, [int]900)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen(60, 60, 0, 0, $bmp.Size)
  $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Bmp)
  $g.Dispose(); $bmp.Dispose()
}
Cap 'D:\code\awesome-editor\focusZ\tools\pg0.bmp'
[PG]::Key(0x22)   # VK_NEXT = PageDown
Start-Sleep -Milliseconds 40
Cap 'D:\code\awesome-editor\focusZ\tools\pg40.bmp'
Start-Sleep -Milliseconds 50
Cap 'D:\code\awesome-editor\focusZ\tools\pg90.bmp'
Start-Sleep -Milliseconds 120
Cap 'D:\code\awesome-editor\focusZ\tools\pg210.bmp'
Write-Output "ok"