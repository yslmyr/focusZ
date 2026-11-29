// Single Win32/GDI+/D2D header boundary, translated by build.zig.
#define NOMINMAX 1
#define WIN32_LEAN_AND_MEAN 1
#define UNICODE 1
#define _UNICODE 1
// Disable MinGW fortify wrappers: their translated bodies are not used.
#define _FORTIFY_SOURCE 0

#include <windows.h>
#include <shellapi.h> // CommandLineToArgvW
#include <commdlg.h> // GetSaveFileNameW
#include <shobjidl.h> // IFileOpenDialog / IShellItem
#include <imm.h> // IME composition/candidate anchoring
// GDI+ flat API needs PROPID from propidl.h.
#include <propidl.h>
#include <gdiplus.h>
#include <dwmapi.h>
#include <d2d1.h>
#include <d2d1_1.h>
#include <dwrite.h>
#include <dwrite_3.h> // In-memory font interfaces
#include <d3d11.h>
#include <dxgi.h>
#include <dxgi1_2.h> // Flip-model swapchain
