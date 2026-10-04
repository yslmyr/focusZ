// Single shared C binding module for the whole project.
// build.zig translates c.h through the official translate-c package.
// Keep this facade so all users share the same Win32/GDI+/COM types.
pub const w = @import("win32");
