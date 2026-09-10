param(
  [string]$OutFile = "D:\code\awesome-editor\focusZ\tools\shot.png",
  [string]$Title = "",            # exact window title; empty = full screen
  [int]$X = -1, [int]$Y = -1, [int]$W = -1, [int]$H = -1,
  [switch]$Dump = $false,          # dump row/col color analysis to stdout
  [switch]$Screen = $false,        # capture entire virtual screen (DPI-aware)
  [string]$RawBmp = ""           # also save a raw BMP for Node-side pixel analysis
)
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class UA {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, System.Text.StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  public static IntPtr Found = IntPtr.Zero;
  public static string Need = "";
  public static bool Cb(IntPtr h, IntPtr l) {
    if (!IsWindowVisible(h)) return true;
    var sb = new System.Text.StringBuilder(256); GetWindowTextW(h, sb, 256);
    if (sb.ToString() == Need && Found == IntPtr.Zero) { Found = h; return false; }
    return true;
  }
  public static IntPtr FindWindowByTitle(string title) {
    Need = title; Found = IntPtr.Zero;
    EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    return Found;
  }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
"@
[void][UA]::SetProcessDPIAware()
$wrect = New-Object UA+RECT
$hwnd = [IntPtr]::Zero
if ($Title -ne "") {
  $hwnd = [UA]::FindWindowByTitle($Title)
  if ($hwnd -eq [IntPtr]::Zero) { Write-Output "WINDOW NOT FOUND: $Title"; exit 1 }
  [void][UA]::GetWindowRect($hwnd, [ref]$wrect)
  $X = $wrect.Left; $Y = $wrect.Top; $W = $wrect.Right - $wrect.Left; $H = $wrect.Bottom - $wrect.Top
}
if ($Screen) {
  $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
  $X = 0; $Y = 0; $W = $vs.Width; $H = $vs.Height
}
if ($W -lt 0) { $W = [System.Windows.Forms.SystemInformation]::VirtualScreen.Width }
if ($H -lt 0) { $H = [System.Windows.Forms.SystemInformation]::VirtualScreen.Height }
$bmp = New-Object System.Drawing.Bitmap($W, $H)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($X, $Y, 0, 0, $bmp.Size)
$bmp.Save($OutFile, [System.Drawing.Imaging.ImageFormat]::Png)
if ($RawBmp -ne "") { $bmp.Save($RawBmp, [System.Drawing.Imaging.ImageFormat]::Bmp) }
$g.Dispose(); $bmp.Dispose()
Write-Output "SAVED $OutFile rect=($X,$Y,$W,$H)"
if ($Dump) {
  $b2 = New-Object System.Drawing.Bitmap($OutFile)
  $w2 = $b2.Width; $h2 = $b2.Height
  Write-Output "SIZE ${w2}x${h2}"
  $sb = New-Object System.Text.StringBuilder
  $x2 = $w2 - 60
  while ($x2 -lt $w2) {
    $c = $b2.GetPixel($x2, [int]($h2/2));
    [void]$sb.AppendFormat("x={0}:({1},{2},{3}) ", $x2, $c.R, $c.G, $c.B)
    $x2 += 6
  }
  Write-Output $sb.ToString()
  $b2.Dispose()
}
