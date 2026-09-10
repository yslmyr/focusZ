param([string]$Action = "run")
Add-Type '
using System;
using System.Text;
using System.Runtime.InteropServices;
public class F3 {
    public delegate bool CB(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(CB cb, IntPtr l);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int max);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
}
'
Add-Type -AssemblyName System.Drawing

$script:palHwnd = [IntPtr]::Zero
$script:targetPid = 0

function Find-Palette {
    $script:palHwnd = [IntPtr]::Zero
    $cb = {
        param($h, $l)
        $wpid = 0
        [F3]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
        if ($wpid -eq $script:targetPid) {
            $sb = New-Object System.Text.StringBuilder 128
            [F3]::GetClassNameW($h, $sb, 128) | Out-Null
            if ($sb.ToString() -eq 'FocusedPalette') { $script:palHwnd = $h }
        }
        return $true
    }
    [F3]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null
    return $script:palHwnd
}

function Get-Live {
    return @(Get-Process focusZ -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 })
}

if ($Action -eq "theme") {
    # commit a theme end-to-end through the palette
    $ps = Get-Live
    if ($ps.Count -ne 1) { Write-Output ("live count: " + $ps.Count); exit 1 }
    $main = $ps[0].MainWindowHandle
    $script:targetPid = $ps[0].Id
    # Alt+X -> command palette
    [F3]::PostMessageW($main, 0x0104, [IntPtr]0x58, [IntPtr]0x20000001) | Out-Null
    [F3]::PostMessageW($main, 0x0105, [IntPtr]0x58, [IntPtr]0xC0000000) | Out-Null
    Start-Sleep -Milliseconds 700
    $pal = Find-Palette
    Write-Output ("palette: " + $pal)
    if ($pal -eq [IntPtr]::Zero) { exit 1 }
    # type "theme" via WM_CHAR
    foreach ($ch in 't','h','e','m','e') {
        [F3]::PostMessageW($pal, 0x0102, [IntPtr][byte][char]$ch, [IntPtr]0x00000001) | Out-Null
        Start-Sleep -Milliseconds 60
    }
    # Enter
    [F3]::PostMessageW($pal, 0x0100, [IntPtr]0x0D, [IntPtr]0x001C0001) | Out-Null
    Start-Sleep -Milliseconds 900
    # theme list: Down Down Enter (commits third theme)
    [F3]::PostMessageW($pal, 0x0100, [IntPtr]0x28, [IntPtr]0x00500001) | Out-Null
    Start-Sleep -Milliseconds 150
    [F3]::PostMessageW($pal, 0x0100, [IntPtr]0x28, [IntPtr]0x00500001) | Out-Null
    Start-Sleep -Milliseconds 300
    [F3]::PostMessageW($pal, 0x0100, [IntPtr]0x0D, [IntPtr]0x001C0001) | Out-Null
    Start-Sleep -Milliseconds 900
    $alive = Get-Live
    Write-Output ("alive: " + $alive.Count)
}

if ($Action -eq "pixel") {
    $ps = Get-Live
    if ($ps.Count -lt 1) { Write-Output "DEAD"; exit 1 }
    $r = New-Object F3+RECT
    [F3]::GetWindowRect($ps[0].MainWindowHandle, [ref]$r) | Out-Null
    $bmp = New-Object System.Drawing.Bitmap(1920, 1080)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen(0, 0, 0, 0, $bmp.Size)
    $g.Dispose()
    $cx = [int](($r.L + $r.R) / 2); $cy = [int](($r.T + $r.B) / 2)
    $c = $bmp.GetPixel($cx, $cy)
    Write-Output ("center: #{0:X2}{1:X2}{2:X2}" -f $c.R, $c.G, $c.B)
    $c2 = $bmp.GetPixel($r.L + 60, [int](($r.T + $r.B) / 2))
    Write-Output ("gutter: #{0:X2}{1:X2}{2:X2}" -f $c2.R, $c2.G, $c2.B)
    $bmp.Dispose()
    Write-Output ("title: " + $ps[0].MainWindowTitle)
}
