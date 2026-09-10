Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices; using System.Text;
public static class MON2 {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern uint GetGuiResources(IntPtr hProc, uint flags);
  [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
  [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
  public static int Count(int pid, uint flag) {
    IntPtr h = OpenProcess(0x1000, false, pid);
    uint n = GetGuiResources(h, flag);
    CloseHandle(h);
    return (int)n;
  }
}
"@
[void][MON2]::SetProcessDPIAware()
$p = Get-Process focusZ -ErrorAction Stop
Write-Host ("pid=" + $p.Id + " USER=" + [MON2]::Count($p.Id, 0) + " GDI=" + [MON2]::Count($p.Id, 1))