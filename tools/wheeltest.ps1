Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class WK {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern void SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern uint SendInput(uint n, ref INPUT i, int sz);
  [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT mi; }
  [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, System.Text.StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  public static IntPtr Found = IntPtr.Zero;
  public static bool Cb(IntPtr h, IntPtr l) {
    if (!IsWindowVisible(h)) return true;
    var sb = new System.Text.StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString() == "test_scroll.txt - Focused (Zig + GDI+)") { Found = h; return false; }
    return true;
  }
  public static IntPtr FindIt() { Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero); return Found; }
  public static void Wheel(int delta) {
    INPUT i = new INPUT(); i.type = 0;
    i.mi.dx = 0; i.mi.dy = 0; i.mi.mouseData = (uint)delta; i.mi.dwFlags = 0x0800; i.mi.time = 0;
    SendInput(1, ref i, Marshal.SizeOf(typeof(INPUT)));
  }
}
"@
[void][WK]::SetProcessDPIAware()
$h = [WK]::FindIt()
if ($h -eq [IntPtr]::Zero) { Write-Output "NOT FOUND"; exit 1 }
[void][WK]::SetForegroundWindow($h)
[WK]::SetCursorPos(900, 800)
Start-Sleep -Milliseconds 100
function Cap($file) {
  $bmp = New-Object System.Drawing.Bitmap(900, 700)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen(100, 100, 0, 0, $bmp.Size)
  $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
}
[WK]::Wheel(-120)
Start-Sleep -Milliseconds 35
Cap('D:\code\awesome-editor\focusZ\tools\wheel_t35.png')
Start-Sleep -Milliseconds 100
Cap('D:\code\awesome-editor\focusZ\tools\wheel_t135.png')
Start-Sleep -Milliseconds 400
Cap('D:\code\awesome-editor\focusZ\tools\wheel_done.png')
Write-Output "captured 3 frames"