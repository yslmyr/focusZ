Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class DWM2 {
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
  public static string Wheel() {
    Found = IntPtr.Zero;
    EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    if (Found == IntPtr.Zero) return "notfound";
    // WM_MOUSEWHEEL = 0x020A; wParam high word = delta -120 (0xFF88), low word = 0
    IntPtr wp = (IntPtr)((long)0x00FF000000 + 0xFF88);
    SendMessageW(Found, 0x020A, wp, IntPtr.Zero);
    return "sent to " + Found.ToInt64();
  }
}
"@
[void][DWM2]::SetProcessDPIAware()
[DWM2]::Wheel()
[DWM2]::Wheel()