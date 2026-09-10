# c8 visual test driver: background build system end-to-end.
# Stages (screenshot after each):
#   1. F5            -> [demo] build finishes, output + errors:1 in panel
#   2. Ctrl+F7       -> [long] ping running (key_binding from [[build commands]])
#   3. Ctrl+F9       -> build_kill_running_command -> KILLED
param([string]$WorkDir = "D:\code\awesome-editor\focusZ")
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class Native {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
}
"@
[Native]::SetProcessDPIAware() | Out-Null

function Shot([string]$name) {
    Start-Sleep -Milliseconds 350
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap($b.Width, $b.Height)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
    $g.Dispose()
    $bmp.Save("$WorkDir\$name", [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Write-Host "shot $name"
}

# Real keyboard events (PostMessage'd WM_KEYDOWN does NOT update
# GetKeyState, so modifier combos must come through the input path).
function Key([byte]$vk) {
    [Native]::keybd_event($vk, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 80
    [Native]::keybd_event($vk, 0, 2, [UIntPtr]::Zero) # KEYEVENTF_KEYUP
    Start-Sleep -Milliseconds 120
}
function CtrlKey([byte]$vk) {
    Key 0x11 # VK_CONTROL
    [Native]::keybd_event($vk, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 80
    [Native]::keybd_event($vk, 0, 2, [UIntPtr]::Zero)
    [Native]::keybd_event(0x11, 0, 2, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 150
}

$proc = Start-Process -FilePath "$WorkDir\zig-out\bin\focusZ.exe" -ArgumentList "$WorkDir\src\paint.zig" -WorkingDirectory $WorkDir -PassThru
Start-Sleep -Seconds 2
$proc.Refresh()
$script:hwnd = $proc.MainWindowHandle
if ($script:hwnd -eq [IntPtr]::Zero) { throw "no hwnd" }
Write-Host "hwnd: $hwnd"
# real input needs the window foreground (Alt-tap unlocks SetForegroundWindow)
[Native]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
[Native]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
[Native]::SetForegroundWindow($script:hwnd) | Out-Null
Start-Sleep -Milliseconds 400

# stage 1: F5 default build ([demo])
Key 0x74
Start-Sleep -Seconds 2
Shot "vis_c8_1_done.png"

# stage 2: Ctrl+F7 -> [long] ping, let ~4 lines stream in
CtrlKey 0x76
Start-Sleep -Seconds 4
Shot "vis_c8_2_running.png"

# stage 3: Ctrl+F9 kill (keymap binding from focus-config)
CtrlKey 0x78
Start-Sleep -Seconds 1
Shot "vis_c8_3_killed.png"

Stop-Process -Id $proc.Id -Force
Write-Host "done"
