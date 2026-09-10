using System; using System.Text; using System.Runtime.InteropServices;
public static class Drv {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder sb, int m);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int m);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern uint GetDoubleClickTime();
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L,T,R,B; }
  public static IntPtr Found = IntPtr.Zero;
  public static string NeedCls = "";
  public static bool Cb(IntPtr h, IntPtr l) {
    var c = new StringBuilder(128); GetClassNameW(h, c, 128);
    if (c.ToString() == NeedCls) { Found = h; return false; }
    return true;
  }
  public static string DumpWindows() {
    var sb = new StringBuilder();
    foreach (IntPtr h in All()) {
      var t = new StringBuilder(128); GetWindowTextW(h, t, 128);
      var cl = new StringBuilder(128); GetClassNameW(h, cl, 128);
      RECT r; GetWindowRect(h, out r);
      sb.Append(cl.ToString()).Append("|").Append(t.ToString()).Append("|vis=").Append(IsWindowVisible(h)).Append("|").Append(r.L).Append(",").Append(r.T).Append(",").Append(r.R-r.L).Append("x").Append(r.B-r.T).Append("; ");
    }
    return sb.ToString();
  }
  public static System.Collections.Generic.List<IntPtr> All() {
    var list = new System.Collections.Generic.List<IntPtr>();
    EnumWindows((h, l) => {
      var cl = new StringBuilder(128); GetClassNameW(h, cl, 128);
      string s = cl.ToString();
      if (s.StartsWith("Focused") || s.StartsWith("GDI+")) list.Add(h);
      return true;
    }, IntPtr.Zero);
    return list;
  }
  public static bool ShotPalette(string path) {
    IntPtr h = FindPalette();
    if (h == IntPtr.Zero) return false;
    RECT r; GetWindowRect(h, out r);
    return Capture(r.L, r.T, r.R - r.L, r.B - r.T, path);
  }
  [DllImport("gdi32.dll")] public static extern bool BitBlt(IntPtr d, int x, int y, int w, int hh, IntPtr s, int sx, int sy, int rop);
  [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr h);
  [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleBitmap(IntPtr h, int w, int hh);
  [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr h, IntPtr o);
  [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr h);
  [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr h);
  [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr h, IntPtr dc);
  [DllImport("user32.dll")] public static extern IntPtr GetWindowDC(IntPtr h);
  [DllImport("gdi32.dll")] public static extern int GetDIBits(IntPtr dc, IntPtr bmp, uint start, uint lines, byte[] bits, ref BITMAPINFO bi, uint usage);
  [StructLayout(LayoutKind.Sequential)] public struct BITMAPINFOHEADER { public uint biSize; public int biWidth; public int biHeight; public ushort biPlanes; public ushort biBitCount; public uint biCompression; public uint biSizeImage; public int biXPelsPerMeter; public int biYPelsPerMeter; public uint biClrUsed; public uint biClrImportant; }
  [StructLayout(LayoutKind.Sequential)] public struct BITMAPINFO { public BITMAPINFOHEADER bmiHeader; public uint bmiColors; }
  public static bool Capture(int x, int y, int w, int h, string path) {
    IntPtr screen = GetDC(IntPtr.Zero);
    IntPtr mem = CreateCompatibleDC(screen);
    IntPtr bmp = CreateCompatibleBitmap(screen, w, h);
    IntPtr old = SelectObject(mem, bmp);
    BitBlt(mem, 0, 0, w, h, screen, x, y, 0x00CC0020);
    var bi = new BITMAPINFO();
    bi.bmiHeader.biSize = (uint)Marshal.SizeOf(typeof(BITMAPINFOHEADER));
    bi.bmiHeader.biWidth = w; bi.bmiHeader.biHeight = -h;
    bi.bmiHeader.biPlanes = 1; bi.bmiHeader.biBitCount = 32; bi.bmiHeader.biCompression = 0;
    byte[] bits = new byte[w * h * 4];
    GetDIBits(mem, bmp, 0, (uint)h, bits, ref bi, 0);
    SelectObject(mem, old); DeleteObject(bmp); DeleteDC(mem); ReleaseDC(IntPtr.Zero, screen);
    System.IO.File.WriteAllBytes(path + ".raw", bits);
    return true;
  }
  public static IntPtr FindNotify() {
    NeedCls = "FocusedNotify"; Found = IntPtr.Zero;
    EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    return Found;
  }
  public static IntPtr FindEditor() {
    NeedCls = "FocusedEditorZig"; Found = IntPtr.Zero;
    EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    return Found;
  }
  public static IntPtr FindPalette() {
    NeedCls = "FocusedPalette"; Found = IntPtr.Zero;
    EnumWindows(new EnumProc(Cb), IntPtr.Zero);
    if (Found == IntPtr.Zero) return IntPtr.Zero;
    return Found;
  }
  public static bool IsVisible(IntPtr h) { return IsWindowVisible(h); }
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  public static IntPtr Find(string cls) { NeedCls = cls; Found = IntPtr.Zero; EnumWindows(new EnumProc(Cb), IntPtr.Zero); return Found; }
  public static string Title(IntPtr h) { var t = new StringBuilder(512); GetWindowTextW(h, t, 512); return t.ToString(); }
  public static long LP(int x, int y) { return (long)((y << 16) | (x & 0xFFFF)); }
  public static void ClickAt(IntPtr h, int x, int y, bool dbl) {
    SendMessageW(h, 0x0200, IntPtr.Zero, (IntPtr)LP(x,y));
    SendMessageW(h, 0x0201, (IntPtr)1, (IntPtr)LP(x,y));
    SendMessageW(h, 0x0202, IntPtr.Zero, (IntPtr)LP(x,y));
    if (dbl) {
      System.Threading.Thread.Sleep((int)(GetDoubleClickTime() / 4));
      SendMessageW(h, 0x0203, (IntPtr)2, (IntPtr)LP(x,y));
      SendMessageW(h, 0x0202, IntPtr.Zero, (IntPtr)LP(x,y));
    }
  }
  public static void Wheel(IntPtr h, int delta, int x, int y) {
    long wp = (long)((delta << 16) & 0xFFFF0000);
    SendMessageW(h, 0x020A, (IntPtr)wp, (IntPtr)LP(x,y));
  }
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  // The app reads modifiers with GetKeyState (process input queue), which
  // SendMessage does not update — injected input is the only faithful way.
  public static void Mods(bool ctrl, bool shift, bool alt, bool down) {
    uint up = down ? 0u : 0x0002u;
    if (ctrl) keybd_event(0x11, 0, up, UIntPtr.Zero);
    if (shift) keybd_event(0x10, 0, up, UIntPtr.Zero);
    if (alt) keybd_event(0x12, 0, up, UIntPtr.Zero);
    System.Threading.Thread.Sleep(45);
  }
  public static void Tap(IntPtr h, int vk) {
    SetForegroundWindow(h);
    keybd_event((byte)vk, 0, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(45);
    keybd_event((byte)vk, 0, 0x0002, UIntPtr.Zero);
    System.Threading.Thread.Sleep(45);
  }
  public static void Key(IntPtr h, int vk, bool ctrl, bool shift) {
    const uint UP = 0x0002;
    SetForegroundWindow(h);
    System.Threading.Thread.Sleep(40);
    if (ctrl) keybd_event(0x11, 0, 0, UIntPtr.Zero);
    if (shift) keybd_event(0x10, 0, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(20);
    keybd_event((byte)vk, 0, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(20);
    keybd_event((byte)vk, 0, UP, UIntPtr.Zero);
    System.Threading.Thread.Sleep(20);
    if (shift) keybd_event(0x10, 0, UP, UIntPtr.Zero);
    if (ctrl) keybd_event(0x11, 0, UP, UIntPtr.Zero);
    System.Threading.Thread.Sleep(60);
  }
  public static void CharKey(IntPtr h, char c) {
    SetForegroundWindow(h);
    short vk = VkKeyScan(c);
    byte b = (byte)(vk & 0xFF);
    bool shift = (vk & 0x100) != 0;
    if (shift) keybd_event(0x10, 0, 0, UIntPtr.Zero);
    keybd_event(b, 0, 0, UIntPtr.Zero);
    keybd_event(b, 0, 0x0002, UIntPtr.Zero);
    if (shift) keybd_event(0x10, 0, 0x0002, UIntPtr.Zero);
    System.Threading.Thread.Sleep(30);
  }
  [DllImport("user32.dll")] public static extern short VkKeyScan(char ch);
  public static void Text(IntPtr h, string s) { foreach (char c in s) CharKey(h, c); }
  public static int[] Rect(IntPtr h) { RECT r; GetWindowRect(h, out r); return new int[] { r.L, r.T, r.R-r.L, r.B-r.T }; }
}