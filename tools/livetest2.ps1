Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class W3 {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern void SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern uint SendInput(uint n, ref INPUT i, int sz);
  [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT mi; }
  [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
  public static void Wheel(int delta) {
    INPUT i = new INPUT(); i.type = 0; i.mi.dx = 0; i.mi.dy = 0; i.mi.mouseData = (uint)delta; i.mi.dwFlags = 0x0800; i.mi.time = 0;
    SendInput(1, ref i, Marshal.SizeOf(typeof(INPUT)));
  }
}
"@
[void][W3]::SetProcessDPIAware()
function Cap2($file) {
  $bmp = New-Object -TypeName System.Drawing.Bitmap -ArgumentList @([int]580, [int]960)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen(2300, 60, 0, 0, $bmp.Size)
  $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Bmp)
  $g.Dispose(); $bmp.Dispose()
}
[W3]::SetCursorPos(1400, 800)
Start-Sleep -Milliseconds 200
[W3]::Wheel(-120)
Start-Sleep -Milliseconds 150
Cap2 'D:\code\awesome-editor\focusZ\tools\t150.bmp'
Start-Sleep -Milliseconds 500
Cap2 'D:\code\awesome-editor\focusZ\tools\t650.bmp'
Start-Sleep -Milliseconds 1100
Cap2 'D:\code\awesome-editor\focusZ\tools\t1750.bmp'
Start-Sleep -Milliseconds 1600
Cap2 'D:\code\awesome-editor\focusZ\tools\t3350.bmp'
Write-Output "ok"