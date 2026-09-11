// Single shared C import for the whole project.
// All Win32 + GDI+ symbols come from here so every module sees the
// same cimport types (HDC, HWND, GpGraphics, ...).
pub const w = @cImport({
    @cDefine("NOMINMAX", "1");
    @cDefine("WIN32_LEAN_AND_MEAN", "1");
    @cDefine("UNICODE", "1");
    @cDefine("_UNICODE", "1");
    // mingw's fortify inlines for wcscat/wcscpy translate into unused local
    // extern structs, which is a hard error in ReleaseSafe ("unused local
    // constant", adversarial review r2 0.2) - disabling fortify restores the
    // documented audit build. (__MINGW_FORTIFY_LEVEL=0 does NOT help.)
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("windows.h");
    @cInclude("shellapi.h"); // CommandLineToArgvW
    @cInclude("commdlg.h"); // GetSaveFileNameW (Save As dialog)
    // IME window anchoring: ImmGetContext / ImmSetCompositionWindow /
    // ImmSetCandidateWindow (candidate list following the caret). Links imm32.
    @cInclude("imm.h");
    // gdiplusflat.h needs PROPID from propidl.h (zig's mingw headers don't
    // pull it in automatically, unlike the Windows SDK).
    @cInclude("propidl.h");
    @cInclude("gdiplus.h");
    @cInclude("dwmapi.h");
    // Direct2D / DirectWrite / Direct3D11 backend (render.zig). dwrite_3.h
    // has the factory interfaces up to IDWriteFactory5 (in-memory fonts);
    // dxgi1_2.h has the flip-model swapchain (IDXGISwapChain1) used to
    // present the D2D frame without a CPU copy.
    @cInclude("d2d1.h");
    @cInclude("d2d1_1.h");
    @cInclude("dwrite.h");
    @cInclude("dwrite_3.h");
    @cInclude("d3d11.h");
    @cInclude("dxgi.h");
    @cInclude("dxgi1_2.h");
});
