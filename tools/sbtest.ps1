Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class T {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern void SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern uint SendInput(uint n, ref INPUT i, int sz);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT mi; }
  [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  public static IntPtr Found = IntPtr.Zero;
  public static bool Cb(IntPtr h, IntPtr l) {
    if (!IsWindowVisible(h)) return true;
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString() == "test_scroll.txt - Focused (Zig + GDI+)") { Found = h; return false; }
    return true;
  }
  public static IntPtr FindIt() { Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero); return Found; }
  public static void Wheel(int delta) {
    INPUT i = new INPUT(); i.type = 0; i.mi.dx = 0; i.mi.dy = 0; i.mi.mouseData = (uint)delta; i.mi.dwFlags = 0x0800; i.mi.time = 0;
    SendInput(1, ref i, Marshal.SizeOf(typeof(INPUT)));
  }
  public static string WinRects() {
    IntPtr h = FindIt();
    if (h == IntPtr.Zero) return "notfound";
    RECT wr, cr;
    GetWindowRect(h, out wr);
    GetClientRect(h, out cr);
    return "win=" + wr.L + "," + wr.T + "," + wr.R + "," + wr.B + " client=" + cr.L + "," + cr.T + "," + cr.R + "," + cr.B;
  }
}
"@
[void][T]::SetProcessDPIAware()
$h = [T]::FindIt()
if ($h -eq [IntPtr]::Zero) { Write-Output "NOT FOUND"; exit 1 }
[void][T]::SetForegroundWindow($h)
# 1) maximize via system command
[T]::SendMessageW($h, 0x0112, [IntPtr]0xF030, [IntPtr]::Zero)
Start-Sleep -Milliseconds 900
Write-Host ("MAX " + [T]::WinRects())
function Cap($file, $x0, $y0, $w, $h) {
  Write-Host ("CAP " + $file + " w=" + $w + " h=" + $h + " x0=" + $x0 + " y0=" + $y0)
  $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]$w, [int]$h)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($x0, $y0, 0, 0, $bmp.Size)
  $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
}
# 2) move cursor NEAR the scrollbar (fade-in area) but far enough left
[T]::SetCursorPos(2000, 800)
Start-Sleep -Milliseconds 250
Cap 'D:\code\awesome-editor\focusZ\tools\sb_near.png' 2300 60 580 900
# 3) wheel down one notch -> scrollbar becomes fully visible; capture during + after
[T]::SetCursorPos(2000, 800)
Start-Sleep -Milliseconds 120
[T]::Wheel(-120)
Start-Sleep -Milliseconds 120
Cap 'D:\code\awesome-editor\focusZ\tools\sb_scroll.png' 2300 60 580 900
Start-Sleep -Milliseconds 300
Cap 'D:\code\awesome-editor\focusZ\tools\sb_hold.png' 2300 60 580 900
Start-Sleep -Milliseconds 1600
Cap 'D:\code\awesome-editor\focusZ\tools\sb_faded.png' 2300 60 580 900
Write-Output "done"