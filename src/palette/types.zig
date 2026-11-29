//! Pure palette data types & layout constants (Wave 2 DAG decoupling):
//! zero project imports so `palette/{draw,filter,win}.zig`, `palette.zig`,
//! and `app.zig` form a clean DAG without cyclic `@import` edges.

pub const SearchFileKind = enum { file, build };

pub const Mode = enum { commands, files, search, projects, projects_delete, themes, languages, ui_langs };

pub const ProjectItem = struct {
    name: []const u8,
    path: []const u8,
    active: bool = false,
};

pub const SearchResult = struct {
    file: []const u8, // borrowed from main's file list (persists)
    line: usize, // 1-based
    text: []const u8, // borrowed from main's search arena
    /// file = open the path; build = show the build panel (report step #4).
    /// Copied from SearchFile.kind — checked AFTER the palette closed, so a
    /// flag beats a string compare on possibly-freed bytes.
    kind: SearchFileKind = .file,
};

pub const max_results = 256;
pub const list_cap: usize = 12; // visible rows

/// Soft-shadow parameters (focus draws its dialogs with a shader-soft
/// SHADOW_DARK shadow ~2 chars wide; GDI+ has no blur, so the shadow is
/// approximated with stacked low-alpha rounded rects inside this margin).
pub const shadow_margin: f32 = 18.0; // px @96dpi on every side of the content
pub const shadow_steps: usize = 12; // gradient bands from outer edge to content
/// Alpha of the INNERMOST band; the bands stack (SourceOver), so the
/// cumulative shadow density at the content edge is ~4.5x this value
/// (~50%, focus's SHADOW_DARK).
pub const shadow_peak_alpha: u32 = 0x1C;
pub const content_radius: f32 = 8.0; // panel corner radius @96dpi
