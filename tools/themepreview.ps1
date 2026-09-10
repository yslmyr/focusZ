
param(
  [string]$Exe = "D:\code\awesome-editor\focusZ\focusZ.exe",
  [string]$WorkDir = "D:\code\awesome-editor\focusZ"
)
Get-Process focusZ -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class LP2 {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool attach);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  public static IntPtr Found = IntPtr.Zero;
  public static string Need = "";
  public static bool Cb(IntPtr h, IntPtr l) {
    if (!IsWindowVisible(h)) return true;
    var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString().Contains(Need)) { Found = h; return false; }
    return true;
  }
  public static IntPtr FindBySubstring(string t) { Need = t; Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero); return Found; }
  public static IntPtr FoundCls = IntPtr.Zero;
  public static string NeedCls = "";
  public static bool CbCls(IntPtr h, IntPtr l) {
    if (!IsWindowVisible(h)) return true;
    var sb = new StringBuilder(256); GetClassNameW(h, sb, 256);
    if (sb.ToString() == NeedCls) { FoundCls = h; return false; }
    return true;
  }
  public static IntPtr FindByClass(string c) { NeedCls = c; FoundCls = IntPtr.Zero; EnumWindows(new EnumProc(CbCls), IntPtr.Zero); return FoundCls; }
  public static bool Force(IntPtr h) {
    if (SetForegroundWindow(h)) return true;
    IntPtr fg = GetForegroundWindow();
    uint ft = GetWindowThreadProcessId(fg, IntPtr.Zero);
    uint mt = GetCurrentThreadId();
    if (ft != mt) AttachThreadInput(ft, mt, true);
    bool ok = SetForegroundWindow(h);
    if (ft != mt) AttachThreadInput(ft, mt, false);
    return ok;
  }
}
"@
[void][LP2]::SetProcessDPIAware()

# PrintWindow renders the window's own surface: occlusion-proof (the theme
# palette popup and the console would otherwise cover the editor area).
function Bg([IntPtr]$h) {
  $wr = New-Object LP2+RECT
  [void][LP2]::GetWindowRect($h, [ref]$wr)
  $w = $wr.R - $wr.L; $ht = $wr.B - $wr.T
  $bmp = New-Object System.Drawing.Bitmap($w, $ht)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $hdc = $g.GetHdc()
  [void][LP2]::PrintWindow($h, $hdc, 2)
  $g.ReleaseHdc($hdc)
  $g.Dispose()
  $c = $bmp.GetPixel([int]($w * 0.94), [int]($ht * 0.68))
  $bmp.Dispose()
  return ("{0:X2}{1:X2}{2:X2}" -f $c.R, $c.G, $c.B)
}

$p = Start-Process -FilePath $Exe -WorkingDirectory $WorkDir -PassThru
Start-Sleep -Seconds 3
$h = [LP2]::FindBySubstring("Focused [")
if ($h -eq [IntPtr]::Zero) { Write-Output "EDITOR NOT FOUND"; Stop-Process -Id $p.Id -Force; exit 1 }
[void][LP2]::Force($h)
Start-Sleep -Milliseconds 600
$base = Bg $h
Write-Output ("baseline (default theme)      = " + $base)

function OpenThemeList() {
  [System.Windows.Forms.SendKeys]::SendWait("%x")
  Start-Sleep -Milliseconds 800
  [System.Windows.Forms.SendKeys]::SendWait("choose_theme")
  Start-Sleep -Milliseconds 700
  [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
  Start-Sleep -Milliseconds 1000
}

OpenThemeList
if ([LP2]::FindByClass("FocusedPalette") -eq 0) { Write-Output "PALETTE DID NOT OPEN"; Stop-Process -Id $p.Id -Force; exit 1 }
$open0 = Bg $h
Write-Output ("on open (first list entry)    = " + $open0)

[System.Windows.Forms.SendKeys]::SendWait("{DOWN}")
Start-Sleep -Milliseconds 900
$down1 = Bg $h
[System.Windows.Forms.SendKeys]::SendWait("{DOWN}")
Start-Sleep -Milliseconds 900
$down2 = Bg $h
[System.Windows.Forms.SendKeys]::SendWait("{UP}")
Start-Sleep -Milliseconds 900
$up1 = Bg $h
Write-Output ("Down #1 (next theme)          = " + $down1)
Write-Output ("Down #2 (next theme)          = " + $down2)
Write-Output ("Up   (back to Down #1)        = " + $up1)

[System.Windows.Forms.SendKeys]::SendWait("nord")
Start-Sleep -Milliseconds 1000
$nord = Bg $h
Write-Output ("typed 'nord'                  = " + $nord + "  (nord 2E3440 / nord-midnight 1D2129)")

[System.Windows.Forms.SendKeys]::SendWait("{BACKSPACE 4}")   # clear the "nord" filter first
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait("basic")
Start-Sleep -Milliseconds 1000
$light = Bg $h
Write-Output ("typed 'basic'                 = " + $light + "  (basic-light FFFFFF)")

[System.Windows.Forms.SendKeys]::SendWait("{ESC}")
Start-Sleep -Milliseconds 1000
$esc = Bg $h
Write-Output ("after Esc                     = " + $esc + "  (expect baseline)")

OpenThemeList
[System.Windows.Forms.SendKeys]::SendWait("nord")
Start-Sleep -Milliseconds 900
[System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
Start-Sleep -Milliseconds 1200
$commit = Bg $h
Write-Output ("after Enter on nord           = " + $commit)

$nordish = ($commit -eq "2E3440" -or $commit -eq "1D2129")
Write-Output ("RESULT arrows_preview    = " + (($down1 -ne $open0) -and ($down2 -ne $down1) -and ($up1 -eq $down1)))
Write-Output ("RESULT live_preview      = " + (($nord -ne $base) -and ($light -eq "FFFFFF")))
Write-Output ("RESULT esc_restores      = " + ($esc -eq $base))
Write-Output ("RESULT enter_commits     = " + $nordish)
Stop-Process -Id $p.Id -Force
