param([int]$Seconds = 60)
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices; using System.Text;
public static class MON3 {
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
[void][MON3]::SetProcessDPIAware()
$p = Get-Process focusZ -ErrorAction SilentlyContinue
if (-not $p) { Write-Output "DEAD at start"; exit 0 }
$t0 = $p.TotalProcessorTime.TotalMilliseconds
for ($i = 0; $i -lt $Seconds; $i += 10) {
  Start-Sleep -Seconds 10
  $p = Get-Process focusZ -ErrorAction SilentlyContinue
  if (-not $p) { Write-Output ("DEAD after " + ($i + 10) + "s"); exit 0 }
  $cpu = $p.TotalProcessorTime.TotalMilliseconds - $t0
  Write-Host ("t+" + ($i + 10) + "s cpu_ms=" + [int]$cpu + " gdi=" + [MON3]::Count($p.Id, 1) + " user=" + [MON3]::Count($p.Id, 0))
}