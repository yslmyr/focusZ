Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class MON {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool GetMonitorInfoW(IntPtr h, ref MONITORINFO mi);
  [DllImport("user32.dll")] public static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprc, MC cb, IntPtr l);
  public delegate bool MC(IntPtr h, IntPtr l);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public uint cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
  public static string Res = "";
  public static bool Cb(IntPtr h, IntPtr l) {
    MONITORINFO mi = new MONITORINFO(); mi.cbSize = (uint)Marshal.SizeOf(typeof(MONITORINFO));
    GetMonitorInfoW(h, ref mi);
    Res += "mon=" + mi.rcMonitor.L + "," + mi.rcMonitor.T + "," + mi.rcMonitor.R + "," + mi.rcMonitor.B +
           " work=" + mi.rcWork.L + "," + mi.rcWork.T + "," + mi.rcWork.R + "," + mi.rcWork.B + " | ";
    return true;
  }
}
"@
[void][MON]::SetProcessDPIAware()
[MON]::EnumDisplayMonitors([IntPtr]::Zero, [IntPtr]::Zero, [MON+MC]{ param($h,$l) return [MON]::Cb($h,$l) }, [IntPtr]::Zero)
[MON]::Res