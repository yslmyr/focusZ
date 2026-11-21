//! Cursor navigation history (report step #5, focus src/history.jai):
//! Ctrl+Alt+Left/Right over the caret's past LOCATIONS — orthogonal to the
//! text undo ledger (which replays content). Entries are (slot, line)
//! anchors: lines survive edits (EditNotification shifts them by
//! lines_delta), byte offsets would not.
//!
//! Recording policy (focus history.jai:201): a jump always records; cursor
//! MOTION records only after the caret has been idle for 1s or moved >= 10
//! lines in one stroke — "the cursor is actively moving, wait" — so a drag
//! or an arrow-key run leaves one entry, not hundreds.
//!
//! The ring is the Workspace's cursor_hist (reused from the old byte-offset
//! history; its two action handlers migrate here).
const std = @import("std");

const app_mod = @import("app.zig");
const editor_manager = @import("editor_manager.zig");
const platform = @import("platform/mod.zig");
const viewport = @import("viewport.zig");

const App = app_mod.App;

/// Recording thresholds (focus history.jai constants).
const idle_threshold_ms: u64 = 1000;
const min_line_threshold: usize = 10;

/// The caret's current anchor: slot index + line.
fn currentAnchor(a: *App) app_mod.HistoryEntry {
    const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.focusCursor().cursor);
    return .{ .slot = a.workspace.active, .line = lc.line };
}

/// Jump the active editor to an entry (slot switch when needed, then line
/// start + centered view). Uses the ANCHOR-FREE jump: landing on a history
/// entry must not push into / truncate the ring being traversed.
/// Jump the active editor to an entry (slot switch when needed, then line
/// start + centered view). Uses the ANCHOR-FREE jump: landing on a history
/// entry must not push into / truncate the ring being traversed. Returns
/// false for a dead entry (its slot was closed since) — callers keep
/// walking instead of swallowing the keypress (step-#5 review P2-2).
fn gotoEntry(a: *App, e: app_mod.HistoryEntry, hwnd: @import("c.zig").w.HWND) bool {
    if (e.slot >= a.workspace.slots.items.len) return false; // closed since: entry is dead
    if (e.slot != a.workspace.active) editor_manager.activateBuffer(a, e.slot);
    a.workspace.editor.clearExtraCursors();
    viewport.jumpToLineNoAnchor(a, e.line);
    editor_manager.updateTitle(a, hwnd);
    @import("app.zig").invalidate(a, hwnd);
    return true;
}

fn push(a: *App, entry: app_mod.HistoryEntry) void {
    const ring = &a.workspace.cursor_hist;
    // Dedup consecutive identical anchors (jumping back and forth between
    // two lines must not flood the ring with copies).
    if (a.workspace.cursor_hist_pos > a.workspace.cursor_hist_head) {
        const last = ring[(a.workspace.cursor_hist_pos - 1) % ring.len];
        if (last.slot == entry.slot and last.line == entry.line) return;
    }
    a.workspace.cursor_hist_len = a.workspace.cursor_hist_pos - a.workspace.cursor_hist_head;
    if (a.workspace.cursor_hist_len == ring.len) {
        a.workspace.cursor_hist_head += 1;
    } else {
        a.workspace.cursor_hist_len += 1;
    }
    ring[a.workspace.cursor_hist_pos % ring.len] = entry;
    a.workspace.cursor_hist_pos += 1;
}

/// Called BEFORE a deliberate jump (go-to-line, bracket jump, build error,
/// search pick): the CURRENT position is what the user may want to come
/// back to. Truncates any forward tail (a new jump invalidates "forward").
pub fn pushCurrentBeforeJump(a: *App) void {
    // Forward tail drop: pos becomes the new end.
    a.workspace.cursor_hist_len = a.workspace.cursor_hist_pos - a.workspace.cursor_hist_head;
    push(a, currentAnchor(a));
}

/// Called on cursor MOVEMENT from the per-frame tick (focus history_update):
/// thresholds decide whether the motion left an entry behind. NO-OP while a
/// traversal is in flight (pos != head + len): recording at that moment would
/// truncate the forward tail the user just navigated into — goForward would
/// die within the same frame (adversarial review of step #5, P0).
pub fn update(a: *App) void {
    if (a.workspace.cursor_hist_pos != a.workspace.cursor_hist_head + a.workspace.cursor_hist_len) return;
    // last_input_tick is a ms stamp from platform.nowTicks() (paint/pane blink).
    const idle_ms = platform.nowTicks() -| a.window.last_input_tick;
    const cur = currentAnchor(a);
    const top: ?app_mod.HistoryEntry = if (a.workspace.cursor_hist_pos > a.workspace.cursor_hist_head)
        a.workspace.cursor_hist[(a.workspace.cursor_hist_pos - 1) % a.workspace.cursor_hist.len]
    else
        null;

    if (top) |t| {
        // Anything to record only if the caret left the top entry's line.
        if (t.slot == cur.slot and t.line == cur.line) return;
        // Motion thresholds: long idle (a "new anchor" of attention) or a
        // big single-stroke line move (PageUp / click far away).
        const lines_moved = if (cur.line > t.line) cur.line - t.line else t.line - cur.line;
        if (idle_ms < idle_threshold_ms and lines_moved < min_line_threshold) return;
    }
    push(a, cur);
}

pub fn goBack(a: *App, hwnd: @import("c.zig").w.HWND) void {
    while (a.workspace.cursor_hist_pos > a.workspace.cursor_hist_head) {
        a.workspace.cursor_hist_pos -= 1;
        const e = a.workspace.cursor_hist[a.workspace.cursor_hist_pos % a.workspace.cursor_hist.len];
        const cur = currentAnchor(a);
        if (e.slot != cur.slot or e.line != cur.line) {
            if (gotoEntry(a, e, hwnd)) return; // dead slot: keep walking (P2-2)
        }
    }
}

pub fn goForward(a: *App, hwnd: @import("c.zig").w.HWND) void {
    // Forward lives in [pos, head + len); skip entries equal to here.
    const end = a.workspace.cursor_hist_head + a.workspace.cursor_hist_len;
    while (a.workspace.cursor_hist_pos < end) {
        const e = a.workspace.cursor_hist[a.workspace.cursor_hist_pos % a.workspace.cursor_hist.len];
        a.workspace.cursor_hist_pos += 1;
        const cur = currentAnchor(a);
        if (e.slot != cur.slot or e.line != cur.line) {
            if (gotoEntry(a, e, hwnd)) return; // dead slot: keep walking
        }
    }
}

/// Compact history ring on closing a tab, dropping dead entries for
/// `closed_slot` and shifting higher slot indices down while keeping cursor
/// traversal position accurate.
pub fn onCloseSlot(a: *App, closed_slot: usize) void {
    const ring = &a.workspace.cursor_hist;
    var tmp: [app_mod.cursor_history]app_mod.HistoryEntry = @splat(.{});
    const head = a.workspace.cursor_hist_head;
    const end = head + a.workspace.cursor_hist_len;
    const old_pos = a.workspace.cursor_hist_pos;
    var kept: usize = 0;
    var new_pos: usize = 0;
    var idx = head;
    while (idx < end) : (idx += 1) {
        const e = ring[idx % ring.len];
        if (e.slot == closed_slot) continue;
        var out = e;
        if (out.slot > closed_slot) out.slot -= 1;
        tmp[kept] = out;
        kept += 1;
        if (idx < old_pos) new_pos = kept;
    }
    ring.* = tmp;
    a.workspace.cursor_hist_head = 0;
    a.workspace.cursor_hist_len = kept;
    a.workspace.cursor_hist_pos = new_pos;
}

/// Shift every live entry on the ACTIVE buffer by an EditNotification's line
/// delta (report step #2's consumer): history points must survive edits.
pub fn shiftForEdit(a: *App, n: @import("buffer.zig").EditNotification) void {
    const ring = &a.workspace.cursor_hist;
    const lc = a.workspace.buffer.byteToLineCol(@min(n.offset, a.workspace.buffer.len));
    const edit_line: isize = @intCast(lc.line);
    const on_edit_line: isize = if (lc.col == 0) edit_line else edit_line + 1;
    const head = a.workspace.cursor_hist_head;
    const end = head + a.workspace.cursor_hist_len;
    for (a.workspace.slots.items, 0..) |slot, slot_idx| {
        if (slot.buffer != a.workspace.buffer) continue;
        var idx = head;
        while (idx < end) : (idx += 1) {
            const e = &ring[idx % ring.len];
            if (e.slot != slot_idx) continue;
            if (@as(isize, @intCast(e.line)) >= on_edit_line) {
                const moved = @as(isize, @intCast(e.line)) + n.lines_delta;
                e.line = if (moved < 0) 0 else @intCast(moved);
            }
        }
    }
}
