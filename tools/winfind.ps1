Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class WQ2 {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  public static string Res = "";
  public static bool Cb(IntPtr h, IntPtr l) {
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString().Contains("test_scroll")) {
      RECT r; GetWindowRect(h, out r);
      Res = "hwnd=" + h.ToInt64() + " vis=" + IsWindowVisible(h) + " iconic=" + IsIconic(h) + " rect=" + r.L + "," + r.T + "," + r.R + "," + r.B;
      return false;
    }
    return true;
  }
  public static string Run() {
    Res = "none";
    EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    return Res;
  }
}
"@
[void][WQ2]::SetProcessDPIAware()
[WQ2]::Run()