//! Generic confirm dialog (plan 4.3, focus's src/widgets/generic_confirm_dialog.jai):
//! a question with N buttons, each carrying the key codes that answer it and
//! the result that answer maps to. The dialog is deliberately dumb - it turns
//! events into a `Result` and the host decides what that means.
//!
//! focus's contract is kept: Enter activates the FOCUSED button (index 0), Tab
//! / Shift-Tab move the focus, and a button's key codes answer directly. The
//! close-unsaved-changes confirm lists Save FIRST (saving is the safe choice
//! when closing), so Enter takes the non-destructive option, and the Ctrl+W
//! echo (a control character) never answers.
const std = @import("std");
const input = @import("../input/input.zig");
const app_mod = @import("../app.zig");
const platform = @import("../platform/mod.zig");

const App = app_mod.App;

// The pure dialog machinery (types / generic widget / button tables) lives
// in confirm.zig so App can aggregate the state while importing only types
// (architecture review 2026-09-26, A5). This file keeps the App-coupled
// orchestration; everything is re-exported for the existing call sites.
const confirm = @import("confirm.zig");
pub const Result = confirm.Result;
pub const Tone = confirm.Tone;
pub const Button = confirm.Button;
pub const GenericConfirmDialog = confirm.GenericConfirmDialog;
pub const unsaved_buttons = confirm.unsaved_buttons;
pub const answerForKey = confirm.answerForKey;
pub const CloseDetails = confirm.CloseDetails;
pub const CloseDialog = confirm.CloseDialog;
pub const QuitDetails = confirm.QuitDetails;
pub const QuitDialog = confirm.QuitDialog;
pub const ActiveDialog = confirm.ActiveDialog;

/// The dialog currently waiting for an answer, and its buttons.
/// Moved to app.zig beside the confirm state (single shared copy — paint
/// carried a verbatim clone, rectification re-review); re-exported here.
pub const activeDialog = @import("../app.zig").activeDialog;
pub const activeButtons = @import("../app.zig").activeButtons;

/// Host glue: one event while a confirm dialog is up.
pub fn handleEvent(a: *App, ev: input.Event) bool {
    const which = activeDialog(a);
    if (which == .none) return false;
    // Hover tracking (focus draw_button's hot state): hit-test the shared
    // layout on every move and light the button under the pointer. Change-
    // gated so wandering the message line costs no repaint.
    if (ev.kind == .mouse_move) {
        var hover: usize = std.math.maxInt(usize);
        if (@import("../paint.zig").confirmDialogLayout(a)) |lay| {
            const fx: f32 = @floatFromInt(ev.x);
            const fy: f32 = @floatFromInt(ev.y);
            for (lay.buttons[0..lay.count], 0..) |r, i| {
                if (@import("../viewport.zig").rectContains(r, fx, fy)) {
                    hover = i;
                    break;
                }
            }
        }
        if (a.confirm_hover != hover) {
            a.confirm_hover = hover;
            @import("../app.zig").invalidate(a, a.window.hwnd);
        }
        return true; // modal: moves feed the dialog only
    }
    // Buttons are clickable (focus draw_button answers on click; a click
    // OUTSIDE the box cancels - draw_generic_confirm_dialog's outside rule).
    if (ev.kind == .mouse_button) {
        if (ev.button == .mouse_left and ev.pressed) {
            if (@import("../paint.zig").confirmDialogLayout(a)) |lay| {
                const fx: f32 = @floatFromInt(ev.x);
                const fy: f32 = @floatFromInt(ev.y);
                var hit: ?Result = null;
                for (lay.buttons[0..lay.count], 0..) |r, i| {
                    if (@import("../viewport.zig").rectContains(r, fx, fy)) {
                        hit = lay.results[i];
                        break;
                    }
                }
                const outside = !@import("../viewport.zig").rectContains(lay.box, fx, fy);
                resolve(a, which, hit orelse (if (outside) Result.cancel else Result.pending));
            } else {
                resolve(a, which, .cancel); // not laid out (never painted): treat as outside
            }
        }
        return true; // modal: swallows the rest of the pointer stream
    }
    if (ev.kind == .text_input) {
        const r = if (which == .quit) blk: {
            _ = a.quit_confirm.handleText(ev.utf32);
            break :blk a.quit_confirm.result;
        } else if (which == .save_conflict) blk: {
            _ = a.save_conflict.handleText(ev.utf32);
            break :blk a.save_conflict.result;
        } else blk: {
            _ = a.confirm.handleText(ev.utf32);
            break :blk a.confirm.result;
        };
        resolve(a, which, r);
        return true;
    }
    if (ev.kind != .keyboard) return true;
    const r = if (which == .quit) blk: {
        _ = a.quit_confirm.handleKey(ev);
        break :blk a.quit_confirm.result;
    } else if (which == .save_conflict) blk: {
        _ = a.save_conflict.handleKey(ev);
        break :blk a.save_conflict.result;
    } else blk: {
        _ = a.confirm.handleKey(ev);
        break :blk a.confirm.result;
    };
    resolve(a, which, r);
    return true;
}

/// Route an answer to the dialog that asked (quit vs close).
fn resolve(a: *App, which: ActiveDialog, result: ?Result) void {
    switch (which) {
        .quit => quitAnswered(a, result),
        .save_conflict => saveConflictAnswered(a, result),
        else => answer(a, result),
    }
}

/// The save-conflict dialog's answer (rectification re-review #11):
/// Overwrite re-runs the save past the mtime guard; Cancel drops back with
/// the buffer untouched (still dirty — a pending quit gate simply re-asks).
pub fn saveConflictAnswered(a: *App, result: ?Result) void {
    if (result == null or result.? == .pending) return;
    const r = result.?;
    a.save_conflict.close(r);
    a.confirm_hover = std.math.maxInt(usize);
    if (r == .ok or r == .ok_to_all) {
        @import("../editor_manager.zig").saveFileOverwrite(a);
    }
    @import("../app.zig").invalidate(a, a.window.hwnd);
}

/// Apply the quit dialog's answer (focus's deferred quit: save-all first,
/// the discard skips saving, cancel withdraws). Re-entrant: saving runs the
/// quit gate again, so a cancelled/failed save re-asks instead of quitting.
fn quitAnswered(a: *App, result: ?Result) void {
    if (result == null or result.? == .pending) return;
    const r = result.?;
    a.quit_confirm.close(r);
    a.quit_pending = false;
    @import("../app.zig").closeOverlay(a); // canonical reset (fixes-recheck r2 P3)

    switch (r) {
        .ok, .ok_to_all => saveAllDirtyForQuit(a),
        .no_to_all => finalQuit(a),
        else => @import("../app.zig").invalidate(a, a.window.hwnd),
    }
}

/// Save every dirty buffer (untitled ones prompt for a path, exactly like
/// Ctrl+S), then run the quit gate again: all clean -> quit; anything still
/// dirty (a cancelled prompt, a failed save) -> the dialog re-arms.
fn saveAllDirtyForQuit(a: *App) void {
    const em = @import("../editor_manager.zig");
    const saved = a.workspace.active;
    var i: usize = 0;
    while (i < a.workspace.slots.items.len) : (i += 1) {
        if (!a.workspace.slots.items[i].editor.dirty) continue;
        em.activateBuffer(a, i); // switches buffer/editor too - saveFile must see THIS buffer
        em.saveFileNotify(a);
    }
    if (a.workspace.active != saved) em.activateBuffer(a, saved);
    requestQuit(a);
}

/// The ONE place a quit may proceed (adversarial review r2, P0-6): every
/// path (X button's WM_CLOSE, Alt+F4's .quit action, the dialog's Y) funnels
/// here, and teardown always happens through DestroyWindow -> WM_DESTROY so
/// shutdownBuild / saveSession / destroyBackBuffer / cleanupGlobals cannot
/// be skipped the way a raw PostQuitMessage did.
pub fn finalQuit(a: *App) void {
    a.quit_pending = false;
    if (a.window.hwnd) |h| {
        platform.destroyWindowRaw(h);
    }
    // No window (unit tests): nothing to destroy; the caller's session
    // simply carries on.
}

/// Entry point for every quit request. Dirty buffers get the confirm first.
pub fn requestQuit(a: *App) void {
    @import("../render.zig").trace("requestQuit: already_active={}", .{a.quit_confirm.isActive()});
    for (a.workspace.slots.items) |slot| {
        if (slot.editor.dirty) {
            a.quit_pending = true;
            a.quit_confirm.show();
            a.confirm_hover = std.math.maxInt(usize); // fresh dialog: no stale hover
            // The dialog is its own surface now: any open command-bar overlay
            // comes down (focus closes its overlays for a modal dialog).
            @import("../overlay.zig").closeOverlay(a);
            a.window.last_input_tick = platform.nowTicks();
            // SYNCHRONOUS paint: the user report (2026-09-22) was that the
            // confirm never showed on the FIRST quit attempt - a queued
            // WM_PAINT can sit behind caption-button tracking on the real
            // X-button path. UpdateWindow bypasses the queue entirely.
            @import("../app.zig").invalidateNow(a, a.window.hwnd);
            @import("../render.zig").trace("requestQuit: armed + invalidateNow done", .{});
            return;
        }
    }
    finalQuit(a);
}

/// Apply the close-buffer answer (focus's unsaved dialog on Ctrl+W):
/// Save saves then closes, Don't Save closes discarding, Cancel withdraws.
/// A save that was cancelled or failed leaves the buffer open.
fn answer(a: *App, result: ?Result) void {
    if (result == null or result.? == .pending) return;
    const r = result.?;
    const hwnd = a.window.hwnd;
    a.confirm.close(r);
    @import("../app.zig").closeOverlay(a);
    a.confirm_hover = std.math.maxInt(usize);
    const em = @import("../editor_manager.zig");
    switch (r) {
        .ok, .ok_to_all => {
            em.saveFileNotify(a);
            if (!a.workspace.editor.dirty) {
                em.closeBuffer(a, hwnd);
            } else {
                @import("../app.zig").invalidate(a, hwnd);
            }
        },
        .no_to_all => em.closeBuffer(a, hwnd),
        else => @import("../app.zig").invalidate(a, hwnd),
    }
}

/// Open the close confirm (the ONLY way the dialog becomes visible).
pub fn openClose(a: *App) void {
    a.confirm.show();
    a.confirm_hover = std.math.maxInt(usize); // fresh dialog: no stale hover
    @import("../overlay.zig").closeOverlay(a);
    a.window.last_input_tick = platform.nowTicks();
    @import("../app.zig").invalidateNow(a, a.window.hwnd);
}
