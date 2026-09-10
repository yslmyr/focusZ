Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class HW {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  public delegate bool EnumProc2(IntPtr h, IntPtr l);
  public static IntPtr MainHwnd = IntPtr.Zero;
  public static bool CbMain(IntPtr h, IntPtr l) {
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    var cls = new StringBuilder(256); GetClassNameW(h, cls, 256);
    if (cls.ToString() == "FocusedEditorZig") { MainHwnd = h; return false; }
    return true;
  }
  public static IntPtr FindMain() { MainHwnd = IntPtr.Zero; EnumWindows(new EnumProc(CbMain), IntPtr.Zero); return MainHwnd; }
}
"@
[void][HW]::SetProcessDPIAware()
function Cap($file) {
  $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]1000, [int]900)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen(60, 60, 0, 0, $bmp.Size)
  $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Bmp)
  $g.Dispose(); $bmp.Dispose()
}
$h = [HW]::FindMain()
Write-Host ("main hwnd=" + $h.ToInt64())
Cap 'D:\code\awesome-editor\focusZ\tools\k0.bmp'
# wheel by handle: wparam = (delta<<16)|0 with delta=-120
[void][HW]::SendMessageW($h, 0x020A, [IntPtr](([long]0xFF88) -shl 16), [IntPtr]::Zero)
Start-Sleep -Milliseconds 200
Cap 'D:\code\awesome-editor\focusZ\tools\k200.bmp'
Start-Sleep -Milliseconds 1000
# page down by handle
[void][HW]::SendMessageW($h, 0x0100, [IntPtr]0x22, [IntPtr]::Zero)
[void][HW]::SendMessageW($h, 0x0101, [IntPtr]0x22, [IntPtr]::Zero)
Start-Sleep -Milliseconds 250
Cap 'D:\code\awesome-editor\focusZ\tools\k250.bmp'
Write-Output "ok"