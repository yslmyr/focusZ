//! Build panel widget (plan 4.3). focus gives the panel its own global widget,
//! but it shares the editors' event handler; what the panel really owns is its
//! REGION: while the panel is visible, pointer events inside it belong to the
//! panel and must not move the editor caret.
//!
//! The panel's keys stay in the global key table on purpose (Ctrl+B toggle,
//! F8/Shift-F8 next/previous error, F4/Shift-F4 next/previous error, F5 build):
//! they work whether or not the panel is focused, exactly like focus's
//! Action_Editors defaults.
const std = @import("std");
const input = @import("../input/input.zig");
const app_mod = @import("../app.zig");
const viewport = @import("../viewport.zig");

const App = app_mod.App;

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// Is the panel on screen? Everything else in this file is gated on it.
pub fn visible(a: *const App) bool {
    return a.build.visible;
}

/// Client-space rect the panel occupies: the bottom strip above the status
/// bar (paint.paintBuildPanel draws into exactly this region).
pub fn rect(a: *App) Rect {
    const h = viewport.buildPanelHeight(a);
    const status_h = viewport.statusBarHeight(a);
    const client_h: f32 = @floatFromInt(a.window.client_h);
    return .{
        .x = 0,
        .y = client_h - status_h - h,
        .w = @floatFromInt(a.window.client_w),
        .h = h,
    };
}

pub fn hit(a: *App, x: i32, y: i32) bool {
    const r = rect(a);
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    return fx >= r.x and fx < r.x + r.w and fy >= r.y and fy < r.y + r.h;
}

/// Panel-local events. Only while the panel is visible, and only inside it:
/// a click on the panel is consumed (it must not reposition the caret behind
/// it), everything else falls through to the editors / global key table.
pub fn handleEvent(a: *App, ev: input.Event) bool {
    if (!visible(a)) return false;
    return switch (ev.kind) {
        .mouse_button, .mouse_dblclick => hit(a, ev.x, ev.y),
        else => false,
    };
}
