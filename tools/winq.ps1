Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class WQ {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint flags);
  [DllImport("user32.dll")] public static extern bool GetMonitorInfoW(IntPtr h, ref MONITORINFO mi);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public uint cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
  public static IntPtr Found = IntPtr.Zero;
  public static string Need = "";
  public static bool Cb(IntPtr h, IntPtr l) {
    if (!IsWindowVisible(h)) return true;
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString() == Need) { Found = h; return false; }
    return true;
  }
  public static string Run(string title) {
    Need = title; Found = IntPtr.Zero;
    EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    if (Found == IntPtr.Zero) return "not found";
    RECT wr, cr;
    GetWindowRect(Found, out wr);
    GetClientRect(Found, out cr);
    MONITORINFO mi = new MONITORINFO(); mi.cbSize = (uint)Marshal.SizeOf(typeof(MONITORINFO));
    GetMonitorInfoW(MonitorFromWindow(Found, 2), ref mi);
    return "win=" + wr.L + "," + wr.T + "," + wr.R + "," + wr.B + " client=" + cr.L + "," + cr.T + "," + cr.R + "," + cr.B +
           " zoomed=" + IsZoomed(Found) + " work=" + mi.rcWork.L + "," + mi.rcWork.T + "," + mi.rcWork.R + "," + mi.rcWork.B;
  }
}
"@
[void][WQ]::SetProcessDPIAware()
[WQ]::Run('test_scroll.txt - Focused (Zig + GDI+)')
[WQ]::FindByClass()