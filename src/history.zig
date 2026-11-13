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
    if (a.workspace.cursor_hist_len > 0 and a.workspace.cursor_hist_pos > 0) {
        const last = ring[(a.workspace.cursor_hist_pos - 1) % ring.len];
        if (last.slot == entry.slot and last.line == entry.line) return;
    }
    if (a.workspace.cursor_hist_len < ring.len) a.workspace.cursor_hist_len += 1;
    ring[a.workspace.cursor_hist_pos % ring.len] = entry;
    a.workspace.cursor_hist_pos += 1;
}

/// Called BEFORE a deliberate jump (go-to-line, bracket jump, build error,
/// search pick): the CURRENT position is what the user may want to come
/// back to. Truncates any forward tail (a new jump invalidates "forward").
pub fn pushCurrentBeforeJump(a: *App) void {
    // Forward tail drop: pos becomes the new end.
    a.workspace.cursor_hist_len = @min(a.workspace.cursor_hist_pos, a.workspace.cursor_hist_len);
    push(a, currentAnchor(a));
}

/// Called on cursor MOVEMENT from the per-frame tick (focus history_update):
/// thresholds decide whether the motion left an entry behind. NO-OP while a
/// traversal is in flight (pos != len): recording at that moment would
/// truncate the forward tail the user just navigated into — goForward would
/// die within the same frame (adversarial review of step #5, P0).
pub fn update(a: *App) void {
    if (a.workspace.cursor_hist_pos != a.workspace.cursor_hist_len) return;
    const now = viewport.qpcNow();
    const last_input = a.window.last_input_tick;
    // last_input_tick is a qpcNow() stamp (paint.zig blink cycle); the
    // elapsed ms goes through the cached QPC frequency.
    const freq = viewport.qpcFreqCached(a);
    const idle_ms = if (now > last_input) (now - last_input) * 1000 / freq else 0;
    const cur = currentAnchor(a);
    const top: ?app_mod.HistoryEntry = if (a.workspace.cursor_hist_len > 0 and a.workspace.cursor_hist_pos > 0)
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
    // Lower bound is the WINDOW start (pos - len), not 0: with a full ring
    // the slots below the window hold stale copies of the newest entries —
    // walking into them made navigation "loop back" to recent history
    // (adversarial review of step #5, P1-2).
    while (a.workspace.cursor_hist_pos > a.workspace.cursor_hist_pos -| a.workspace.cursor_hist_len) {
        a.workspace.cursor_hist_pos -= 1;
        const e = a.workspace.cursor_hist[a.workspace.cursor_hist_pos % a.workspace.cursor_hist.len];
        const cur = currentAnchor(a);
        if (e.slot != cur.slot or e.line != cur.line) {
            if (gotoEntry(a, e, hwnd)) return; // dead slot: keep walking (P2-2)
        }
    }
}

pub fn goForward(a: *App, hwnd: @import("c.zig").w.HWND) void {
    // Forward lives in [pos, len); skip entries equal to here.
    while (a.workspace.cursor_hist_pos < a.workspace.cursor_hist_len) {
        const e = a.workspace.cursor_hist[a.workspace.cursor_hist_pos % a.workspace.cursor_hist.len];
        a.workspace.cursor_hist_pos += 1;
        const cur = currentAnchor(a);
        if (e.slot != cur.slot or e.line != cur.line) {
            if (gotoEntry(a, e, hwnd)) return; // dead slot: keep walking
        }
    }
}

/// Shift every entry on the ACTIVE buffer by an EditNotification's line
/// delta (report step #2's consumer): history points must survive edits.
/// Called from flushSiblingEditors' neighborhood — actually from afterEdit,
/// AFTER the flush (the editing editor's own history shifts too).
pub fn shiftForEdit(a: *App, n: @import("buffer.zig").EditNotification) void {
    const ring = &a.workspace.cursor_hist;
    // NOTE the timing: afterEdit runs AFTER the buffer mutated, so the
    // line index is already the NEW one — a byte-offset comparison would
    // compare new-index bytes against a pre-edit offset and silently miss
    // (this bug shipped and was caught by the test). Line-space rule:
    // the edit landed on notification line L. Entries strictly above the
    // edit ride the delta; an entry exactly ON L rides it only when the
    // edit starts at L's column 0 (line-head insert/delete really moves
    // that line's start; a mid-line or end-of-line edit does not)
    // (step-#5 review P2-1). Entries on SHARED-BUFFER slots shift too —
    // the filter is by BUFFER, not by the acting pane (P2-3).
    const lc = a.workspace.buffer.byteToLineCol(@min(n.offset, a.workspace.buffer.len));
    const edit_line: isize = @intCast(lc.line);
    const on_edit_line: isize = if (lc.col == 0) edit_line else edit_line + 1;
    for (a.workspace.slots.items, 0..) |slot, slot_idx| {
        if (slot.buffer != a.workspace.buffer) continue;
        for (ring[0..ring.len]) |*e| {
            if (e.slot != slot_idx) continue;
            if (@as(isize, @intCast(e.line)) >= on_edit_line) {
                const moved = @as(isize, @intCast(e.line)) + n.lines_delta;
                e.line = if (moved < 0) 0 else @intCast(moved);
            }
        }
    }
}
