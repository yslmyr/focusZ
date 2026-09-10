Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class FGW {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  public static IntPtr Found = IntPtr.Zero;
  public static bool Cb(IntPtr h, IntPtr l) {
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString().Contains("Focused (Zig + GDI+)")) { Found = h; return false; }
    return true;
  }
  public static string Run() {
    Found = IntPtr.Zero;
    EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    if (Found == IntPtr.Zero) return "notfound";
    SetForegroundWindow(Found);
    return "found " + Found.ToInt64();
  }
}
"@
[void][FGW]::SetProcessDPIAware()
[FGW]::Run()