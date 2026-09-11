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
  public static int[] ClientRect(IntPtr h) { RECT r; GetClientRect(h, out r); return new int[] { r.L, r.T, r.R-r.L, r.B-r.T }; }
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  public static int[] ClientOrigin(IntPtr h) {
    POINT p = new POINT(); p.X = 0; p.Y = 0;
    ClientToScreen(h, ref p);
    return new int[] { p.X, p.Y };
  }

  /// Raw BGRA top-down pixels of a screen rectangle (GDI BitBlt + GetDIBits).
  public static byte[] Grab(int x, int y, int w, int h) {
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
    return bits;
  }
  // ---- assertable pixel capture (client area of a window) ----
  /// Raw BGRA top-down pixels of the window's client area (bitmap size returned
  /// through the out parameter). The scenario driver compares two grabs to
  /// decide whether a key press actually changed something.
  public static int[] GrabClient(IntPtr h, out byte[] buf) {
    RECT r; GetClientRect(h, out r);
    int cw = r.R - r.L, ch = r.B - r.T;
    POINT o = new POINT(); ClientToScreen(h, ref o);
    buf = Grab(o.X, o.Y, cw, ch);
    return new int[] { cw, ch };
  }
  /// Pixel-difference count plus bounding box between two equally sized grabs.
  public static string Diff(byte[] a, byte[] b, int w) {
    if (a.Length != b.Length) return "SIZE_DIFF " + a.Length + " vs " + b.Length;
    long n = 0; int mnx = int.MaxValue, mxx = -1, mny = int.MaxValue, mxy = -1;
    for (int i = 0; i < a.Length; i += 4) {
      if (a[i] != b[i] || a[i+1] != b[i+1] || a[i+2] != b[i+2]) {
        n++;
        int p = i / 4, x = p % w, y = p / w;
        if (x < mnx) mnx = x; if (x > mxx) mxx = x;
        if (y < mny) mny = y; if (y > mxy) mxy = y;
      }
    }
    if (n == 0) return "IDENTICAL";
    return "diff=" + n + " bbox=(" + mnx + "," + mny + ")-(" + (mxx+1) + "," + (mxy+1) + ")";
  }
  /// Pixel-difference count inside a sub-rectangle (for "did this BAND come
  /// back to its old state" assertions, where a caret move elsewhere is
  /// expected and must not fail the check).
  public static string DiffRegion(byte[] a, byte[] b, int w, int x0, int y0, int cw, int ch) {
    if (a.Length != b.Length) return "SIZE_DIFF " + a.Length + " vs " + b.Length;
    long n = 0; int mnx = int.MaxValue, mxx = -1, mny = int.MaxValue, mxy = -1;
    int x1 = x0 + cw, y1 = y0 + ch;
    for (int y = y0; y < y1; y++) {
      for (int x = x0; x < x1; x++) {
        int i = (y * w + x) * 4;
        if (a[i] != b[i] || a[i+1] != b[i+1] || a[i+2] != b[i+2]) {
          n++;
          if (x < mnx) mnx = x; if (x > mxx) mxx = x;
          if (y < mny) mny = y; if (y > mxy) mxy = y;
        }
      }
    }
    if (n == 0) return "IDENTICAL";
    return "diff=" + n + " bbox=(" + mnx + "," + mny + ")-(" + (mxx+1) + "," + (mxy+1) + ")";
  }

  /// Ink probe: pixels inside the rect that differ from the reference pixel at
  /// (refx, refy) - the local background colour, sampled from a known-empty spot.
  public static long Ink(byte[] buf, int w, int x0, int y0, int cw, int ch, int refx, int refy) {
    int ri = (refy * w + refx) * 4;
    byte rb = buf[ri], rg = buf[ri+1], rr = buf[ri+2];
    long n = 0;
    for (int y = y0; y < y0 + ch; y++) {
      for (int x = x0; x < x0 + cw; x++) {
        int i = (y * w + x) * 4;
        if (Math.Abs(buf[i] - rb) > 12 || Math.Abs(buf[i+1] - rg) > 12 || Math.Abs(buf[i+2] - rr) > 12) n++;
      }
    }
    return n;
  }
  /// Chromatic ink: pixels whose channels differ from each other by more than
  /// the threshold. A colour-emoji glyph lights this up; a monochrome notdef
  /// box or plain text does not.
  public static long ChromeInk(byte[] buf, int w, int x0, int y0, int cw, int ch, int tol) {
    long n = 0;
    for (int y = y0; y < y0 + ch; y++) {
      for (int x = x0; x < x0 + cw; x++) {
        int i = (y * w + x) * 4;
        int b = buf[i], g = buf[i+1], r = buf[i+2];
        if (Math.Abs(r - g) > tol || Math.Abs(g - b) > tol || Math.Abs(r - b) > tol) n++;
      }
    }
    return n;
  }

  // ---- SendInput: the faithful path for modifiers, Unicode text and clicks ----
  [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Explicit)] public struct INPUTUNION { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
  [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public INPUTUNION u; }
  [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint n, INPUT[] inputs, int size);
  const uint INPUT_KEYBOARD = 1, INPUT_MOUSE = 0;
  const uint KEYEVENTF_KEYUP = 0x0002, KEYEVENTF_UNICODE = 0x0004, KEYEVENTF_EXTENDEDKEY = 0x0001;
  const uint MOUSEEVENTF_MOVE = 0x0001, MOUSEEVENTF_ABSOLUTE = 0x8000;
  const uint MOUSEEVENTF_LEFTDOWN = 0x0002, MOUSEEVENTF_LEFTUP = 0x0004;
  public static void RealKey(int vk, bool up) {
    INPUT[] inp = new INPUT[1];
    inp[0].type = INPUT_KEYBOARD;
    inp[0].u.ki.wVk = (ushort)vk;
    inp[0].u.ki.dwFlags = up ? KEYEVENTF_KEYUP : 0;
    SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
  }
  public static void RealMods(bool ctrl, bool shift, bool alt, bool down) {
    if (ctrl) RealKey(0x11, !down);
    if (shift) RealKey(0x10, !down);
    if (alt) RealKey(0x12, !down);
    System.Threading.Thread.Sleep(45);
  }
  public static void RealTap(IntPtr h, int vk) {
    SetForegroundWindow(h);
    System.Threading.Thread.Sleep(40);
    RealKey(vk, false);
    System.Threading.Thread.Sleep(45);
    RealKey(vk, true);
    System.Threading.Thread.Sleep(45);
  }
  /// KEYEVENTF_UNICODE injection: one code unit per event. Surrogate pairs are
  /// sent as their two units, exactly like a real IME's WM_CHAR output.
  public static void UnicodeUnit(ushort unit) {
    INPUT[] inp = new INPUT[2];
    inp[0].type = INPUT_KEYBOARD;
    inp[0].u.ki.wVk = 0; inp[0].u.ki.wScan = unit; inp[0].u.ki.dwFlags = KEYEVENTF_UNICODE;
    inp[1].type = INPUT_KEYBOARD;
    inp[1].u.ki.wVk = 0; inp[1].u.ki.wScan = unit; inp[1].u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
    SendInput(2, inp, Marshal.SizeOf(typeof(INPUT)));
    System.Threading.Thread.Sleep(60);
  }
  public static void UnicodeText(string s) { foreach (char c in s) UnicodeUnit((ushort)c); }
  /// Absolute screen-coordinate left click through SendInput (real WM_*BUTTON
  /// messages with genuine coordinates).
  public static void RealClick(int sx, int sy) {
    int vx = GetSystemMetrics(0), vy = GetSystemMetrics(1);
    INPUT[] inp = new INPUT[1];
    inp[0].type = INPUT_MOUSE;
    inp[0].u.mi.dx = (int)((long)sx * 65535 / (vx - 1));
    inp[0].u.mi.dy = (int)((long)sy * 65535 / (vy - 1));
    inp[0].u.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE;
    SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
    System.Threading.Thread.Sleep(60);
    inp[0].u.mi.dwFlags = MOUSEEVENTF_LEFTDOWN;
    SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
    System.Threading.Thread.Sleep(60);
    inp[0].u.mi.dwFlags = MOUSEEVENTF_LEFTUP;
    SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
    System.Threading.Thread.Sleep(60);
  }
  public static void RealClickClient(IntPtr h, int cx, int cy) {
    int[] o = ClientOrigin(h);
    RealClick(o[0] + cx, o[1] + cy);
  }

  // ---- window-content capture: works while the desktop is locked ----------
  /// PrintWindow(PW_RENDERFULLCONTENT) into a 32bpp top-down DIB. Unlike
  /// CopyFromScreen this reads the window's own DWM surface, so it is immune to
  /// occlusion and to the lock screen covering the display.
  public static byte[] ShotBits(IntPtr h, int w, int hh, uint flags) {
    IntPtr screen = GetDC(IntPtr.Zero);
    IntPtr mem = CreateCompatibleDC(screen);
    var bi = new BITMAPINFO();
    bi.bmiHeader.biSize = (uint)Marshal.SizeOf(typeof(BITMAPINFOHEADER));
    bi.bmiHeader.biWidth = w; bi.bmiHeader.biHeight = -hh;
    bi.bmiHeader.biPlanes = 1; bi.bmiHeader.biBitCount = 32; bi.bmiHeader.biCompression = 0;
    IntPtr bits;
    IntPtr bmp = CreateDIBSection(screen, ref bi, 0, out bits, IntPtr.Zero, 0);
    IntPtr old = SelectObject(mem, bmp);
    bool ok = PrintWindow(h, mem, flags);
    byte[] buf = new byte[w*hh*4];
    if (ok) Marshal.Copy(bits, buf, 0, buf.Length);
    SelectObject(mem, old); DeleteObject(bmp); DeleteDC(mem); ReleaseDC(IntPtr.Zero, screen);
    return buf;
  }
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("gdi32.dll")] public static extern IntPtr CreateDIBSection(IntPtr dc, ref BITMAPINFO bi, uint usage, out IntPtr bits, IntPtr sec, uint off);
  /// Whole-number pixel count of a region that is not the reference colour.
  public static long InkOf(byte[] buf, int w, int x0, int y0, int cw, int ch, int refx, int refy) {
    return Ink(buf, w, x0, y0, cw, ch, refx, refy);
  }

  // ---- queued message injection: works without the foreground ------------
  [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  /// WM_APP_TEST_KEY (0x8000 + 0x51): vk in wparam, modifier bits in lparam.
  /// Only honoured by an app started with FOCUSZ_TEST_INPUT=1.
  public const uint WM_APP_TEST_KEY = 0x8051;
  /// Faithful key lparam: repeat count 1, plus the transition/previous-state
  /// bits for a key-up and the ALT context bit for a system key. Sending 0
  /// instead makes TranslateMessage treat the key-up as a key-down and the app
  /// inserts a stray character (measured: posting WM_KEYUP 'B' with lparam 0
  /// typed a 'b' into the buffer).
  public static IntPtr KeyLParam(int vk, bool up, bool system) {
    long lp = 1;
    if (system) lp |= (1L << 29);
    if (up) lp |= (1L << 30) | (1L << 31);
    return (IntPtr)lp;
  }
  public static bool PostKey(IntPtr h, int vk, bool up) { return PostMessageW(h, up ? 0x0101u : 0x0100u, (IntPtr)vk, KeyLParam(vk, up, false)); }
  public static bool PostSysKey(IntPtr h, int vk, bool up) { return PostMessageW(h, up ? 0x0105u : 0x0104u, (IntPtr)vk, KeyLParam(vk, up, true)); }
  public static bool PostChar(IntPtr h, int cp) { return PostMessageW(h, 0x0102u, (IntPtr)cp, IntPtr.Zero); }
  /// Synthetic key with explicit modifiers (ctrl=1, shift=2, alt=4).
  public static bool PostTestKey(IntPtr h, int vk, int mods) { return PostMessageW(h, WM_APP_TEST_KEY, (IntPtr)vk, (IntPtr)mods); }

  /// Force a full synchronous repaint (InvalidateRect + UpdateWindow, i.e. a
  /// synchronous WM_PAINT into the app) so a FOCUSZ_FRAME_DUMP taken right
  /// afterwards shows the CURRENT state. The app repaints fully because its
  /// own "invalidated" flag stays false for an external invalidation.
  [DllImport("user32.dll")] public static extern bool InvalidateRect(IntPtr h, IntPtr r, bool erase);
  [DllImport("user32.dll")] public static extern bool UpdateWindow(IntPtr h);
  public static void Poke(IntPtr h) {
    InvalidateRect(h, IntPtr.Zero, false);
    UpdateWindow(h);
  }

  // ---- desktop lock detection -------------------------------------------
  [DllImport("user32.dll", SetLastError=true)] public static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool CloseDesktop(IntPtr d);
  [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)] public static extern bool GetUserObjectInformationW(IntPtr o, int index, StringBuilder info, int len, out uint needed);
  /// True when the input desktop is not "Default" (i.e. the lock screen owns
  /// input): real key/mouse injection then never reaches the app.
  public static bool IsLocked() {
    IntPtr d = OpenInputDesktop(0, false, 0x0100 /* DESKTOP_READOBJECTS */);
    if (d == IntPtr.Zero) return true;
    try {
      var sb = new StringBuilder(256); uint need;
      if (!GetUserObjectInformationW(d, 2 /* UOI_NAME */, sb, 512, out need)) return true;
      return sb.ToString() != "Default";
    } finally { CloseDesktop(d); }
  }
}