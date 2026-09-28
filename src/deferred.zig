//! Deferred action queue (focus src/deferred_actions.jai): a FIFO pipeline of
//! small actions that the main loop re-runs each frame until each reports a
//! terminal result. A modal dialog does NOT block: it parks the front action
//! via a TICKET — the action's id is recorded on the dialog, the answer only
//! writes the dialog's result, and the next frame's re-entry consumes it.
//! That turns "save all, asking per conflict, then quit" from a hand-rolled
//! re-entrant state machine into a declarative queue.
//!
//! Results mirror focus's Action_Result (deferred_actions.jai:258):
//!   done   — the action finished; pop it
//!   retry  — the action transformed itself in place (quit -> save_all after
//!            a Save answer); re-run the front WITHOUT popping
//!   wait   — parked on a dialog/external event; retry next frame
//!   cancel — abandon the whole pipeline (user withdrew the quit)
//!
//! Execution point: the tail of drainInputFrame, so an action pushed while
//! dispatching an event runs the SAME frame (requestQuit's dialog still
//! appears synchronously — the original user report, 2026-09-22), and a
//! dialog answer written during dispatch is consumed the same frame.
const std = @import("std");

const app_mod = @import("app.zig");
const editor_manager = @import("editor_manager.zig");
const confirm_mod = @import("widgets/confirm.zig");
const platform = @import("platform/mod.zig");

const App = app_mod.App;

pub const Result = enum { done, retry, wait, cancel };

/// The pipeline focusZ runs. More flows migrate here as they need modal
/// confirmation chains; report step #1 deliberately scopes to the quit
/// flow, the one that already had a hand-rolled re-entrant gate.
pub const Kind = enum {
    /// The quit confirm itself: any dirty buffer -> the dialog; Save grows
    /// this action into quit_save_all and appends a trailing quit action;
    /// Don't Save quits discarding; Cancel withdraws. All clean -> quit now.
    quit_gate,
    /// Save every dirty buffer in slot order (parking on each save-conflict
    /// dialog), then restore the originally active buffer.
    quit_save_all,
};

pub const Action = struct {
    id: u64,
    kind: Kind,
    /// quit_save_all: next slot index to examine.
    slot: usize = 0,
    /// quit_save_all: the buffer that was active when the flow started;
    /// restored when the save pass completes.
    saved_active: usize = 0,
};

/// The one quit entry point (adversarial review r2, P0-6 kept): every quit
/// request becomes the quit_gate action; a Save answer grows the pipeline
/// into [save_all, quit] in place. Confirm FIRST, then save — the accepted
/// focusZ UX (the confirm asks Save / Don't Save / Cancel before anything
/// is written).
///
/// Re-entrancy guard (adversarial review of this file): requestQuit is
/// reachable from INSIDE execute() — saveFileImpl's synchronous Save-As
/// dialog pumps messages, and a WM_CLOSE arriving there lands here while
/// runQuitSaveAll still holds `&a.deferred.items[0]`. Mutating the queue in
/// that window would alias the in-flight action; instead the request is
/// latched and consumed at execute's exit (a flow already running ends with
/// its own gate, so a mid-flow request needs no second pipeline).
pub fn requestQuit(a: *App) void {
    if (a.deferred_executing) {
        a.quit_requested = true;
        return;
    }
    clearQueue(a);
    push(a, .{ .id = 0, .kind = .quit_gate });
}

/// The single quit choke point (teardown ALWAYS via DestroyWindow ->
/// WM_DESTROY so shutdownBuild / saveSession / destroyBackBuffer /
/// cleanupGlobals cannot be skipped). Headless (no window) it is inert —
/// that is what makes the quit flow unit-testable.
pub fn finalQuit(a: *App) void {
    a.quit_pending = false;
    if (a.window.hwnd) |h| {
        platform.destroyWindowRaw(h);
    }
}

/// Run the queue from the front until it drains, parks, or is abandoned.
pub fn execute(a: *App) void {
    a.deferred_executing = true;
    defer {
        a.deferred_executing = false;
        consumeQuitRequest(a);
    }
    while (a.deferred.items.len > 0) {
        const r = switch (a.deferred.items[0].kind) {
            .quit_gate => runQuitGate(a, &a.deferred.items[0]),
            .quit_save_all => runQuitSaveAll(a, &a.deferred.items[0]),
        };
        switch (r) {
            .done => {
                _ = a.deferred.orderedRemove(0);
            },
            .retry => {}, // front action transformed itself; re-run it now
            .wait => return,
            .cancel => {
                clearQueue(a);
                return;
            },
        }
    }
}

/// A quit requested DURING execute (nested message pump): a flow that is
/// still alive ends with its own gate, so the latch only matters when the
/// queue drained empty — arm a fresh gate then (runs next frame).
fn consumeQuitRequest(a: *App) void {
    if (!a.quit_requested) return;
    a.quit_requested = false;
    if (a.deferred.items.len > 0) return;
    clearQueue(a);
    push(a, .{ .id = 0, .kind = .quit_gate });
}

fn runQuitSaveAll(a: *App, act: *Action) Result {
    // Re-entry with a parked save-conflict answer: consume it. Overwrite
    // saves the recorded slot past the mtime guard; Cancel skips that file
    // (it stays dirty, so the trailing quit action re-asks — the long-standing
    // focusZ contract, kept). Both move past the slot: re-arming the SAME
    // conflict would loop forever (fixes-recheck P2 #4).
    if (a.deferred_ticket == act.id and a.deferred_ticket_dialog == .save_conflict) {
        const r = a.save_conflict.result;
        if (r == .pending or r == .uninitiated) return .wait;
        a.deferred_ticket = 0;
        a.save_conflict.close(r);
        a.confirm_hover = std.math.maxInt(usize);
        act.slot = a.save_conflict_slot + 1;
        if (r == .ok or r == .ok_to_all) editor_manager.saveFileOverwrite(a);
        app_mod.invalidate(a, a.window.hwnd);
    }

    // Save dirty buffers in slot order. activateBuffer first: saveFile
    // operates on the ACTIVE buffer (the quit loop's long-standing mechanic).
    while (act.slot < a.workspace.slots.items.len) : (act.slot += 1) {
        if (!a.workspace.slots.items[act.slot].editor.dirty) continue;
        editor_manager.activateBuffer(a, act.slot);
        editor_manager.saveFileNotify(a);
        // A withheld save (mtime guard) armed the dialog: park on it.
        if (a.save_conflict.isActive()) {
            armTicket(a, act.id, .save_conflict);
            return .wait;
        }
        // Saved, failed (already notified), or an unnamed buffer whose
        // synchronous save-as dialog was cancelled: keep going. The trailing
        // quit action re-asks for anything still dirty.
    }
    if (a.workspace.active != act.saved_active) editor_manager.activateBuffer(a, act.saved_active);
    return .done;
}

fn runQuitGate(a: *App, act: *Action) Result {
    // Re-entry with a parked quit-confirm answer.
    if (a.deferred_ticket == act.id and a.deferred_ticket_dialog == .quit) {
        const r = a.quit_confirm.result;
        if (r == .pending or r == .uninitiated) return .wait;
        a.deferred_ticket = 0;
        a.quit_pending = false; // the confirm is leaving the screen whatever the answer
        a.confirm_hover = std.math.maxInt(usize);
        app_mod.invalidate(a, a.window.hwnd);
        switch (r) {
            .ok, .ok_to_all => {
                // Save everything, then ask nothing more: this action grows
                // into the save-all pass and a trailing quit action is
                // appended behind it (retry re-runs the front in place).
                act.* = .{ .id = act.id, .kind = .quit_save_all, .saved_active = a.workspace.active };
                push(a, .{ .id = 0, .kind = .quit_gate });
                return .retry;
            },
            .no_to_all => {
                finalQuit(a);
                return .done;
            },
            else => return .cancel,
        }
    }

    // First entry: dirty buffer -> the confirm; all clean -> quit now.
    for (a.workspace.slots.items) |slot| {
        if (slot.editor.dirty) {
            a.quit_pending = true;
            a.quit_confirm.show();
            armTicket(a, act.id, .quit);
            return .wait;
        }
    }
    finalQuit(a);
    return .done;
}

/// Park a dialog on an action: record the ticket, reset stale hover, drop
/// any open overlay (focus closes overlays for a modal dialog), and paint
/// SYNCHRONOUSLY — the queued WM_PAINT could sit behind caption-button
/// tracking on the real X-button path (user report 2026-09-22).
fn armTicket(a: *App, id: u64, which: confirm_mod.ActiveDialog) void {
    a.deferred_ticket = id;
    a.deferred_ticket_dialog = which;
    a.confirm_hover = std.math.maxInt(usize);
    app_mod.closeOverlay(a);
    a.window.last_input_tick = platform.nowTicks();
    app_mod.invalidateNow(a, a.window.hwnd);
}

fn push(a: *App, act_in: Action) void {
    var act = act_in;
    act.id = a.deferred_next_id;
    a.deferred_next_id += 1;
    a.deferred.append(a.allocator, act) catch {
        // OOM: the pipeline cannot run without queue memory; drop the flow
        // rather than half-arm it. The caller's request simply does nothing.
        clearQueue(a);
    };
}

fn clearQueue(a: *App) void {
    a.deferred.clearRetainingCapacity();
    a.deferred_ticket = 0;
    a.deferred_ticket_dialog = .none;
}
