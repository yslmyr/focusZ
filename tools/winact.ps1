param(
  [string]$Title = "test_scroll.txt - Focused (Zig + GDI+)",
  [string]$Action = "maximize"   # maximize | restore | minimize
)
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class MD {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern IntPtr SetForegroundWindow(IntPtr h);
  public static IntPtr Found = IntPtr.Zero;
  public static string Need = "";
  public static bool Cb(IntPtr h, IntPtr l) {
    if (!IsWindowVisible(h)) return true;
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString() == Need && Found == IntPtr.Zero) { Found = h; return false; }
    return true;
  }
  public static IntPtr FindByTitle(string t) { Need = t; Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero); return Found; }
  public static int DoIt(string title, string action) {
    IntPtr h = FindByTitle(title);
    if (h == IntPtr.Zero) return -1;
    SetForegroundWindow(h);
    if (action == "maximize") return (int)SendMessageW(h, 0x0112, (IntPtr)0xF030, IntPtr.Zero);   // WM_SYSCOMMAND SC_MAXIMIZE
    if (action == "restore") return (int)SendMessageW(h, 0x0112, (IntPtr)0xF120, IntPtr.Zero);     // SC_RESTORE
    if (action == "minimize") { ShowWindow(h, 6); return 0; }
    return 0;
  }
}
"@
$rc = [MD]::DoIt($Title, $Action)
if ($rc -eq -1) { Write-Output "NOT FOUND" } else { Write-Output "OK rc=$rc" }