# VS Code-Style Multi-Line & Multi-Cursor Editing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans (or superpowers:subagent-driven-development) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Refactor `focusZ`'s split single/extra cursor architecture into a unified, dynamic, undoable VS Code-compatible multi-line and multi-cursor editing system across core editing, navigation, line ops, clipboard, LSP completion, mouse/box selection, keybindings, and rendering.

**Architecture:** Replace `Editor.cursor` / `anchor` / `desired_col` / `extra_cursors` / `[64]` caps with an ordered, non-overlapping dynamic cursor set (`inline_primary` + `cursors_buf`) tracked by `primary_index`, `focus_index`, `cursor_history`, and `ColumnBoxState`, backed by `CursorSnapshot` undo/redo groups and an `O(N)` two-pass multi-cursor edit harness. Removing legacy `.cursor`/`.extra_cursors` fields lets the Zig compiler enforce clean migration of every reader and writer across all 22 affected source files.

**Tech Stack:** Zig 0.17, Win32/D2D/DirectWrite/GDI+, `zig build test`, `zig build test-render` (`ReleaseSafe` + leak-checked `std.testing.allocator`), `.\tools\check_layers.ps1`.

**Spec:** [2026-11-13-vscode-multiline-multicursor-design.md](file:///d:/code/awesome-editor/focusZ/docs/superpowers/specs/2026-11-13-vscode-multiline-multicursor-design.md)

## Global Constraints
- `Editor.init(alloc, buf) Editor` must stay infallible with **zero heap allocations** in single-cursor mode (`cursorCount() == 1` uses `inline_primary`, single-cursor `CursorSnapshot` uses inline `one` with `many = &.{}`, and `Edit` groups allocate cursor slices only when `cursorCount() > 1`).
- Every cursor position, selection boundary, word movement, and snapshot clamp must land cleanly on UTF-8 codepoint boundaries and never split CRLF (`\r\n`).
- Layering hard rules in `tools/check_layers.ps1` must pass (`exit 0`): zero `w.<fn>(` / `gdip.<fn>(` calls outside allowed platform/render boundaries; zero upward imports in `src/{platform,input,render,widgets}/`.
- Multi-cursor mutations must pre-allocate scratch storage and capture `cursors_before` BEFORE mutating `Buffer`, preventing partial buffer writes with broken undo entries.
- Cursor cap is `max_cursors = 10_000` (setting `cursor_limit_hit` -> `.n_cursor_limit`); zero fixed `[64]` stack ceilings remain in editing or rendering paths.
- `zig build test`, `zig build test-render` (both default `ReleaseSafe`), and `.\tools\check_layers.ps1` must pass after final changes with zero memory leaks.

## Review Focus
- **Selection Merge Boundary (`[0, 2) + [2, 4)` vs `[0, 2) + [2, 2]`):** Adjacent non-empty selections (e.g. `Ctrl+D` on `"ab"` in `"abab"`) must NOT merge, while overlapping ranges (`s2 < e1`), identical empty carets (`p == p`), and empty carets touching a range boundary DO merge while preserving primary direction.
- **Trailing `col == 0` Exclusion (`Ctrl+L` / Triple-Click):** Multi-line ops (`indentLines`, `unindentLines`, `toggleComment`, `deleteLine`, `duplicateLinesBelow`, `moveLines`) must exclude an ending `col == 0` line when `end > start` and `end_line > start_line` so selecting line 1 via `Ctrl+L` never mutates line 2; `joinLines` excludes trailing `col == 0` only when spanning `>= 2` full lines (`end_line - start_line >= 2`).
- **Sibling Deletion Collapse Merging:** When Pane A deletes a range spanning two sibling cursors in Pane B, `applyEditNotification` must clamp AND normalize/merge Pane B's cursors so sibling cursors never become duplicates.
- **Middle-Mouse / Modifier Drag Capture & Cleanup:** `widgets/mod.zig` allowing `.mouse_middle` requires balanced `setCapture`/`releaseCapture` and `drag_mode` reset on `mouseUp`, window focus loss, or pane switch.
- **`Ctrl+D` Whole-Word vs Punctuation / Wrap-Around Termination:** Empty-caret expansion sets `word_match_whole = true` only on `.word`/`.number` tokens (checked via UTF-8/CJK `CharClass`, not ASCII-only `isWordChar`), never on punctuation runs or empty whitespace, and wrap-around search terminates cleanly without infinite loops.

---

### Task 1: Unified Dynamic Cursor Core & Codebase Field Cutover

**Files:**
- Modify: `src/editor.zig`
- Modify: `src/editor/multicursor.zig` (cursor list/merge helpers only; remove `[64]` caps in merge/setCursors)
- Modify: callers referencing `.cursor` / `.anchor` / `.desired_col` / `.extra_cursors` / `.cursor_overflow` mechanically onto the new cursor API (`src/editor/edit.zig`, `src/editor/linops.zig`, `src/editor/motion.zig`, `src/editor/undo.zig`, `src/actions.zig`, `src/editor_manager.zig`, `src/paint/pane.zig`, `src/paint/caret.zig`, `src/paint/chrome.zig`, `src/viewport.zig`, `src/widgets/editors.zig`, `src/lsp/manager.zig`, `src/search.zig`, `src/history.zig`, `src/test_main.zig`, `src/test_render.zig`)

**Interfaces:**
- Consumes: `Buffer` offset/line utilities (`src/buffer.zig`)
- Produces:
  - `pub const max_cursors: usize = 10_000;` (`src/editor.zig`)
  - `pub const CursorPos = struct { cursor: usize = 0, anchor: usize = 0, desired_col: usize = 0, seq: u64 = 0, pub fn start(self: CursorPos) usize, pub fn end(self: CursorPos) usize, pub fn isEmpty(self: CursorPos) bool, pub fn isReversed(self: CursorPos) bool };`
  - `pub const CursorSnapshot = struct { primary_index: usize = 0, focus_index: usize = 0, one: CursorPos = .{}, many: []CursorPos = &.{} };`
  - `pub const ColumnBoxState = struct { anchor_line: usize, anchor_px: f32, active_line: usize, active_px: f32 };`
  - `Editor` public cursor API: `allCursors(*const Editor) []const CursorPos`, `cursorCount(*const Editor) usize`, `isMultiCursor(*const Editor) bool`, `primary(*const Editor) CursorPos`, `focusCursor(*const Editor) CursorPos`, `setSingle(*Editor, pos: usize, anchor: usize, desired_col: usize) void`, `setSinglePos(*Editor, pos: usize) void`, `setSingleSelection(*Editor, anchor: usize, cursor: usize) void`, `setCursors(*Editor, list: []const CursorPos, primary_idx: usize, focus_idx: usize) !void`, `addCursor(*Editor, cp: CursorPos, make_focus: bool) !void`, `clearExtraCursors(*Editor) void`, `normalizeCursors(*Editor) void`, `captureSnapshot(*const Editor, alloc: Allocator) !CursorSnapshot`, `applySnapshot(*Editor, snap: *const CursorSnapshot, buf: *const Buffer) !void`, `deinitSnapshot(snap: *CursorSnapshot, alloc: Allocator) void`

- [ ] **Step 1: Write failing core cursor normalization & >64 scale unit tests in `src/editor.zig`**

Add tests checking:
1. `"unified cursor normalize preserves adjacent non-empty ranges and merges overlap/empty"`: verifies `[0, 2)` + `[2, 4)` stays 2 cursors, `[0, 3)` + `[2, 5)` merges into `[0, 5)`, `[0, 2)` + empty `[2, 2]` merges preserving primary direction, and empty `[2, 2]` + `[2, 2]` collapses to 1 cursor with `inline_primary`.
2. `"unified cursor scale exceeds 64 limit up to dynamic storage"`: creates 200 distinct cursors via `addCursor` without hitting `cursor_limit_hit`, verifies `cursorCount() == 200` and clean `deinit()` leak check.

- [ ] **Step 2: Run tests to verify failure before core refactor**

Run: `zig build test`
Expected: FAIL (missing `allCursors`, `addCursor`, `normalizeCursors`, etc.).

- [ ] **Step 3: Implement unified `Editor` cursor storage (`inline_primary` + `cursors_buf` + `primary_index` + `focus_index` + `next_cursor_seq` + `cursor_limit_hit`) and `normalizeCursors` in `src/editor.zig` / `src/editor/multicursor.zig`**

Exact merge rule inside `normalizeCursors`:
```zig
// Sort items by (start(), end()), carrying orig_is_primary / orig_is_focus flags.
// Fold adjacent sorted items a (`[s1, e1]`) and b (`[s2, e2]`):
// const overlaps = b.start() < a.end() or
//     (b.start() == a.end() and (a.isEmpty() or b.isEmpty()));
// When merging: bounds become [s1, @max(e1, e2)], seq = @max(a.seq, b.seq),
// direction/desired_col inherited from primary if in pair else higher seq.
// If merged.len == 1, write to inline_primary[0], clearRetainingCapacity(), primary_index=0, focus_index=0.
```
Also update `normalizeCursors` / `setSingle*` / `deinit` to handle zero leaks cleanly.

- [ ] **Step 4: Remove legacy `.cursor`, `.anchor`, `.desired_col`, `.extra_cursors`, `.cursor_overflow` fields on `Editor` and migrate all mechanical field readers/writers across `src/`**

Walk compiler errors from removing the fields cleanly:
- Single-cursor readers (`paint/caret.zig`, `paint/chrome.zig`, `lsp/manager.zig`, `search.zig`, `history.zig`, `viewport.zig`, tests) migrate to `ed.primary()` / `ed.focusCursor()` / `ed.setSinglePos(...)` / `ed.setSingleSelection(...)` / `ed.addCursor(...)`.
- `paint/pane.zig`: replace `[64]CursorPos` stack array with direct `a.workspace.editor.allCursors()` slice read.
- `editor_manager.zig:113`: wire `cursor_limit_hit` to `.n_cursor_limit`.

- [ ] **Step 5: Run full test & layer checks to verify clean green cutover**

Run: `.\tools\check_layers.ps1; zig build test; zig build test-render`
Expected: PASS (`0` layer violations, all tests green with `0` leaks).

---

### Task 2: Multi-Cursor Undo/Redo (`CursorSnapshot`), Immediate Undo/Redo & `Ctrl+U` Cursor Undo

**Files:**
- Modify: `src/editor.zig` (`Edit`, `cursor_history`, `deinit`)
- Modify: `src/editor/undo.zig` (`beginUndoGroup`, `endUndoGroup`, `pushUndo`, `capLedger`, `clearRedo`, `clearUndoRedo`, `undo`, `redo`, `cursorUndo`, `pushCursorHistory`)
- Modify: `src/editor_manager.zig` (`shiftLedger`, `applyEditNotification`, `copyEditorCursor`)
- Test: `src/editor/undo.zig`, `src/test_main.zig:920-992` (plus sibling-pane migration test `:800-865`)

**Interfaces:**
- Consumes: `CursorSnapshot`, `captureSnapshot`, `applySnapshot`, `deinitSnapshot`, `normalizeCursors` from Task 1
- Produces:
  - `Edit.cursors_before: ?CursorSnapshot` & `Edit.cursors_after: ?CursorSnapshot`
  - `Editor.pushCursorHistory(*Editor) void` (snapshots current state into `cursor_history` max 256, coalescing duplicates)
  - `Editor.cursorUndo(*Editor, buf: *const Buffer) !void` (`Ctrl+U` handler)
  - Immediate 1-press `Editor.undo(*Editor) !void` & `Editor.redo(*Editor) !void` restoring full `CursorSnapshot`

- [ ] **Step 1: Write failing multi-cursor undo/redo, `Ctrl+U`, and sibling-collapse tests**

1. In `src/editor/undo.zig`: test `"multi-cursor grouped edit undo/redo restores all cursors and selections"` (3 cursors with selections edit -> cursor changes -> single `undo()` reverts text AND restores all 3 selections & `primary_index`/`focus_index`; single `redo()` restores edited text and post-edit cursors).
2. In `src/editor/undo.zig`: test `"cursorUndo restores cursor history without mutating buffer"` (move -> `Ctrl+D` style add cursor -> move -> `cursorUndo()` pops back step-by-step leaving buffer bytes untouched).
3. Update `src/test_main.zig:920-992` to test VS Code 1-press immediate `undo`/`redo` restoring full snapshots (retiring legacy Focus two-phase re-arm assertion) AND add sibling-pane deletion collapse test where Pane B's 2 cursors in deleted range `[2, 8)` merge to 1 cursor at byte `2`.

- [ ] **Step 2: Run tests to verify failure**

Run: `zig build test`
Expected: FAIL (`undo()` still calls `clearExtraCursors()`, two-phase test contradicts 1-press undo, `cursorUndo` not defined).

- [ ] **Step 3: Upgrade `Edit`, `undo.zig`, `cursor_history`, and `editor_manager.zig`**

- Replace `Edit.cursor_before` / `cursor_after` with `cursors_before: ?CursorSnapshot` / `cursors_after: ?CursorSnapshot`; ensure `freeEdit`, `capLedger`, `clearRedo`, `clearUndoRedo`, and `Editor.deinit` free every snapshot's `.many` slice without double-free on undo<->redo transfers.
- In `beginUndoGroup()`: pre-capture `pending_before_snapshot` (`captureSnapshot`) before touching `Buffer`; in `endUndoGroup()` (and single-entry `pushUndo`): capture `after` snapshot safely and reset `self.col_sel = null; self.word_match_whole = null;`.
- Rewrite `undo()` and `redo()` to remove two-phase cursor-arming checks and `clearExtraCursors()`, restoring `cursors_before`/`cursors_after` immediately in 1 press via `applySnapshot`.
- Implement `pushCursorHistory` (cap 256, shifting oldest off cleanly freeing its `.many`) and `cursorUndo` (`pop()` + `applySnapshot`).
- In `editor_manager.zig`: update `shiftLedger` (`migrateSnapshot` on `cursors_before`/`cursors_after`), update `applyEditNotification` to migrate every cursor in `e.allCursors()` AND every entry in `e.cursor_history`, then call `e.normalizeCursors()` (merging sibling cursors collapsed onto same offset!). Update `copyEditorCursor` on split/duplicate to clone full `CursorSnapshot`.

- [ ] **Step 4: Run tests to verify Task 2 passes cleanly**

Run: `zig build test; zig build test-render`
Expected: PASS (0 leaks, multi-cursor undo/redo + `Ctrl+U` + sibling pane migration tests pass).

---

### Task 3: Linear `O(N)` Edit Harness, Core Multi-Cursor Edits, Auto-Close & LSP Completion

**Files:**
- Modify: `src/editor/multicursor.zig` (`applyEditAcrossCursors`, `insertTextMulti`, `deleteAtAllCursors`, `alignCursors`)
- Modify: `src/editor/edit.zig` (`insertText`, `insertNewlineAutoIndent`, `backspace`, `deleteForward`)
- Modify: `src/editor/linops.zig` (`deleteToLineStart`, `deleteToLineEnd`, `changeCase`, `changeCaseCycle`)
- Modify: `src/editor_manager.zig` (`handleAutoClose`)
- Modify: `src/lsp/manager.zig` (`acceptCompletion`, `currentWordPrefix`, `fireCompletion`, `requestDefinition`)
- Modify: `src/actions.zig` (route word deletes `.delete_left_*` / `.delete_right_*` / line-cuts through unified multi-cursor `Editor` methods)

**Interfaces:**
- Consumes: Task 1 `allCursors`, `setCursors`, `normalizeCursors`; Task 2 `beginUndoGroup`/`endUndoGroup`
- Produces:
  - `pub const CursorEditPlan = struct { del_start: usize, del_end: usize, insert: []const u8, new_cursor: usize, new_anchor: usize, new_desired_col: usize };` (local per-cursor edit spec before shift)
  - `pub fn applyEditAcrossCursors(self: *Editor, buf: *const Buffer, plans: []const CursorEditPlan) !void` in `src/editor/multicursor.zig` (runs Pass 1 descending buffer mutations inside 1 undo group + Pass 2 `O(N)` cumulative delta cursor adjustment + `normalizeCursors`)
  - Multi-cursor `insertNewlineAutoIndent(buf)` preserving per-cursor line indent, multi-cursor word/line deletes (`CharClass`-based `deleteWordLeft`/`deleteWordRight`), multi-cursor `handleAutoClose`, and multi-cursor `lsp.acceptCompletion`

- [ ] **Step 1: Write failing tests for `applyEditAcrossCursors`, auto-indent, auto-close & deletes**

1. `"insertTextMulti and delete across 250 cursors stay O(N) and undo cleanly"`: creates 250 cursors, types `"ab"`, runs `backspace()`, `deleteForward()`, and `undo()` — verifies exact buffer bytes and cursor positions.
2. `"insertNewlineAutoIndent preserves independent per-line indentation across cursors"`: line 0 indented 2 spaces, line 1 indented 6 spaces -> newline at both produces 2-space and 6-space indented new lines respectively.
3. `"handleAutoClose wraps multiple selections and backspaces empty pairs across cursors"`: 3 selected words typed `'('` wraps all 3; 3 `(|)` carets typed `'('` overtype `)` or Backspace removes `()` across all 3 inside 1 undo step.
4. `"word/line deletions operate across all cursors"`: `deleteWordLeft`, `deleteWordRight`, `deleteToLineStart`, `deleteToLineEnd` tested on 3 cursors including CRLF `\r\n` backspace/delete boundary test.

- [ ] **Step 2: Run tests to verify failure**

Run: `zig build test`
Expected: FAIL (`applyEditAcrossCursors` missing, `handleAutoClose` only touches primary, word deletes single-cursor).

- [ ] **Step 3: Implement `applyEditAcrossCursors`, unified edit primitives, `handleAutoClose`, and `lsp.acceptCompletion`**

Algorithm in `applyEditAcrossCursors`:
- Expects `plans.len == self.cursorCount()` matching sorted ascending `allCursors()`.
- Pre-allocate `deltas` & `next_cursors` upfront (heap only if `N > 64`) BEFORE calling `beginUndoGroup()`.
- Pass 1 (`var i = N; while (i > 0) { i -= 1; ... }`): apply `deleteRangeRecorded` (`del_end > del_start`) and `insertAt(del_start, plan.insert)` (`plan.insert.len > 0`), set `deltas[i] = @as(isize, @intCast(plan.insert.len)) - @as(isize, @intCast(plan.del_end - plan.del_start))`, write pre-shift `(new_cursor, new_anchor, new_desired_col)`.
- Pass 2 (`var cum: isize = 0` for `i = 0..N-1`): add `cum` to `next_cursors[i].cursor` and `.anchor`, preserve `seq`, advance `cum += deltas[i]`.
- Write back via `setCursors` (`normalizeCursors`) and `endUndoGroup()`.

Upgrade `insertText`, `insertNewlineAutoIndent`, `backspace`, `deleteForward`, `deleteWordLeft`/`Right` (`CharClass` codepoint-safe), `deleteToLineStart`/`End`, `changeCase`/`Cycle`, `alignCursors`, `handleAutoClose` (per-cursor wrap selection / pair insert / closer skip / pair backspace), and `lsp/manager.zig:acceptCompletion` to execute via `applyEditAcrossCursors`.

- [ ] **Step 4: Run tests to verify Task 3 passes cleanly**

Run: `zig build test; zig build test-render`
Expected: PASS (0 leaks, all Task 3 tests + existing edit/auto-close tests pass).

---

### Task 4: Smart Multi-Cursor Clipboard (`Copy`, `Cut`, `Paste`)

**Files:**
- Modify: `src/app.zig` (`ClipboardMeta` / fields on `EditorManager` or `App` storing `last_copy_text`, `last_copy_segments`, `last_copy_whole_line` + cleanup in `deinit`)
- Modify: `src/editor_manager.zig` (`doCopy`, `doCut`, `doPaste`, `cleanupGlobals`)
- Modify: `src/actions.zig` (ensure `.cut_to_start_of_line` / `.cut_to_end_of_line` delegate cleanly or update clipboard coherently)
- Test: `src/test_main.zig`

**Interfaces:**
- Consumes: Task 3 `applyEditAcrossCursors`, `allCursors`
- Produces: Multi-cursor VS Code Copy/Cut/Paste inside `src/editor_manager.zig` (testable pure helper `computeCopySegments` & `planMultiPaste` usable in `test_main.zig` without Win32 clipboard flake + real OS clipboard call!)

- [ ] **Step 1: Write failing tests for multi-cursor copy dedup, whole-line paste-above, and 1:1 / Excel trailing-`\r\n` paste distribution**

Tests in `src/test_main.zig`:
1. `"multi-cursor empty-caret copy deduplicates same-line cursors and cuts uniquely"`: 2 empty cursors on line 1 + 1 empty cursor on line 2 -> copy produces 2 lines (not 3), `whole_line == true`; cut removes line 1 once and line 2 once cleanly.
2. `"multi-cursor paste distributes 1:1 on matching line count including trailing CRLF"`: 3 cursors pasting `"foo\r\nbar\r\nbaz\r\n"` distributes `"foo"`, `"bar"`, `"baz"`; mismatching line count pastes full text at every cursor.
3. `"single-cursor whole-line copy pastes above current line keeping column"`: empty-caret `Ctrl+C` on line 0 (`"abc\n"`), move to line 1 col 2 (`"xyz"`), `Ctrl+V` inserts `"abc\n"` above line 1 while cursor remains at `"xy|z"`.

- [ ] **Step 2: Run tests to verify failure**

Run: `zig build test`
Expected: FAIL (`computeCopySegments`/`planMultiPaste` not defined, current `doCopy`/`doPaste` primary-only).

- [ ] **Step 3: Implement `doCopy`, `doCut`, `doPaste` and pure helpers in `src/editor_manager.zig` (+ state cleanup in `cleanupGlobals`)**

Extract testable pure helpers `buildCopyPayload(ed, buf, alloc)` and `applyPasteText(ed, buf, text, internal_match, whole_line_flag, cached_segments)` called by `doCopy`/`doCut`/`doPaste`, verifying `last_copy_segments` / `last_copy_text` are freed cleanly on overwrite and `cleanupGlobals`/`deinit`.

- [ ] **Step 4: Run tests to verify Task 4 passes cleanly**

Run: `zig build test; .\tools\check_layers.ps1`
Expected: PASS.

---

### Task 5: Multi-Line & Line-Wise Operations (`src/editor/linops.zig`)

**Files:**
- Modify: `src/editor/linops.zig`
- Modify: `src/actions.zig` (`.indent_or_go_to_next_tabstop`, `.indent`, `.unindent`, `.toggle_block_comment`, etc.)
- Modify: `src/editor.zig` (expose parameterized `indentLinesWithWidth` / `unindentLinesWithWidth`)
- Test: `src/editor.zig` / `src/editor/linops.zig`

**Interfaces:**
- Consumes: Task 3 `applyEditAcrossCursors`
- Produces:
  - `collectMergedLineSpans(ed: *const Editor, buf: *const Buffer, alloc: Allocator) ![]LineSpan` (with trailing `col == 0` exclusion when `end > start and end_line > start_line`)
  - `indentLinesWithWidth(self: *Editor, buf: *const Buffer, width: usize) !void` & `unindentLinesWithWidth(self: *Editor, buf: *const Buffer, width: usize) !void` (keeping zero-arg `indentLines(self, buf)` / `unindentLines(self, buf)` using `indent_unit.len` for existing tests)
  - `indentOrNextTabstop(self: *Editor, buf: *const Buffer, tab_size: usize) !void` (`Tab` behavior: if any cursor spans multiple lines -> `indentLinesWithWidth`; else per-cursor spaces `tab_size - (char_col % tab_size)` via `applyEditAcrossCursors`)
  - Multi-cursor + multi-line `toggleComment`, `toggleBlockComment`, `joinLines`, `joinLinesTight`, `duplicateLinesBelow`, `moveLines`, `deleteLine`, `deleteLineAndGoUp`, `newLineBelow`, `newLineAbove`, `sortLines`

- [ ] **Step 1: Write failing tests covering multi-line & multi-cursor line ops**

1. `"Tab indents multi-line selection keeping col-0 anchor; Shift+Tab unindents without affecting trailing col-0 line"`: select lines `0..1` ending at col 0 of line 2 -> `Tab` indents ONLY lines 0 and 1, keeps `anchor == 0`, respects arbitrary `tab_size` (e.g. 2 spaces AND 5 spaces); single-line `Tab` inserts up to next `tab_size` stop per cursor.
2. `"toggleComment and toggleBlockComment work across multi-cursors"`: 2 cursors spanning disjoint lines toggle `//` at minimum common indent; 2 inline selections wrap/unwrap `/* ... */`.
3. `"joinLines and joinLinesTight join full multi-line selection or L+L+1 across cursors"`: 3-line selection -> 1 line on `Ctrl+J`; 2 separate single-line cursors each join with their next line cleanly inside 1 undo step.
4. `"duplicateLinesBelow, moveLines, deleteLine, newLineBelow/Above handle deduplicated multi-cursor blocks"`: 2 cursors on same line don't double-delete or double-insert; 2 cursors on disjoint blocks duplicate/move both blocks accurately with preserved cursor offsets.

- [ ] **Step 2: Run tests to verify failure**

Run: `zig build test`
Expected: FAIL.

- [ ] **Step 3: Refactor `src/editor/linops.zig` and wire `src/actions.zig`**

Implement `collectMergedLineSpans` and apply each line-wise transformation in descending line/block order inside one `beginUndoGroup()` .. `endUndoGroup()`, adjusting all cursor `cursor` / `anchor` offsets accurately (preserving col-0 selection anchors on indented first lines, mapping cursors cleanly onto duplicated/moved blocks, clamping `deleteLine` / `newLineBelow`/`Above`).

- [ ] **Step 4: Run tests to verify Task 5 passes cleanly**

Run: `zig build test`
Expected: PASS (including existing `"M1: indentLines is one undo step"` and `"H2: moveLines with a >16KB line block loses no bytes"`).

---

### Task 6: Multi-Cursor Navigation, `CharClass` Word Unification, `Ctrl+L`, Spawning & Occurrence Match

**Files:**
- Modify: `src/editor/motion.zig` (`moveLeft`, `moveRight`, `moveUp`, `moveDown`, `moveHome`, `moveEnd`, `moveWordLeft`, `moveWordRight`, `selectAll`, `jumpToMatchingBracket`, `moveToEmptyLine`)
- Modify: `src/editor/multicursor.zig` (`selectWordOrAddCursor`, `nextOccurrence`, `moveSelectionToNextWord`, `selectAllOccurrences`, `createCursorRelative`, `addCursorsToLineEnds`, `addCursorsToLineStarts`, `swapSelections`, `removeLastExtraCursor`)
- Modify: `src/editor/linops.zig` (`selectLine` downward extension)
- Modify: `src/viewport.zig` (`moveUpVisual`, `moveDownVisual` across all cursors)
- Modify: `src/actions.zig` (call unified multi-cursor word jumps & visual vertical motions)

**Interfaces:**
- Consumes: `Editor` cursor API & `CharClass` classifier (`src/editor.zig`)
- Produces:
  - `Editor.moveByWord(*Editor, buf: *const Buffer, dir_right: bool, through_word: bool, shift: bool) void`
  - `Editor.moveToFileEdge(*Editor, end: bool, shift: bool) void`
  - Fixed `createCursorRelative` (advances from every cursor preserving `desired_col` across short/empty lines + sets `focus_index` to frontier added cursor)
  - Fixed `addCursorsToLineEnds` / `Starts` (replaces single selection cleanly without leaving stray original primary cursor)
  - `selectLine` (`Ctrl+L`) extending downward line-by-line across cursors
  - `Ctrl+D` / Skip / `Ctrl+Shift+L` with UTF-8 `CharClass` whole-word check + wrap-around search + `max_cursors` bound + `cursor_history` push

- [ ] **Step 1: Write failing tests for spawning, `Ctrl+L`, wrap-around `Ctrl+D`, CJK matching & multi-cursor motions**

1. `"createCursorRelative repeats 5x downward and retains desired_col across blank line"`: lines `"abcdef"`, `""`, `"ab"`, `"abcdef"`, `"abcdef"` -> starting at `(0, 4)`, 4 presses of down spawn create 5 cursors ending with col 4 on lines 3 and 4.
2. `"selectLine extends downward incrementally across repeat presses"`: `Ctrl+L` twice on `"a\nb\nc\n"` selects lines 0 and 1 cleanly (`[0, 4)` -> `Ctrl+L` still doesn't include `"c"`? `[0, 2)` then `[0, 4)`).
3. `"Ctrl+D supports CJK whole-word match, wrap-around, skip last, and adjacent non-merge"`: `"中文x 中文 abab"` -> `Ctrl+D` on `"中文"` skips `"中文x"` when started from caret, finds `"中文"`, wraps around cleanly; `Ctrl+D` on `"ab"` yields `[start1, end1)` + `[start2, end2)` without merging; `moveSelectionToNextWord` replaces only highest-seq cursor.
4. `"addCursorsToLineEnds replaces multi-line selection without stray original primary"`: 3 lines selected -> `addCursorsToLineEnds` yields exactly 3 cursors at EOLs, NOT 4.
5. `"all navigation commands (Left/Right/Up/Down/Home/End/Word) transform all cursors and preserve primary on Esc"`: verifies multi-cursor smart Home toggle, Shift selection, `swapSelections`, and `Esc` collapse to `primary_index`.

- [ ] **Step 2: Run tests to verify failure**

Run: `zig build test`
Expected: FAIL.

- [ ] **Step 3: Implement multi-cursor motion, `CharClass` word helpers, spawning, `Ctrl+L` extend, and occurrence matching**

Upgrade `motion.zig`, `viewport.zig` (`moveUpVisual`/`moveDownVisual`), `multicursor.zig`, `linops.zig:selectLine`, and `actions.zig` cleanly. Ensure `cursor_history` records pre-op snapshots before discrete cursor topology jumps (`Ctrl+D`, `Ctrl+Shift+L`, `createCursorRelative`, `addCursorsToLineEnds`, `selectLine`, `selectAll`, file/word jumps, `Esc`).

- [ ] **Step 4: Run tests to verify Task 6 passes cleanly**

Run: `zig build test; zig build test-render`
Expected: PASS.

---

### Task 7: VS Code Keymap Alignment & Command Dispatch (`commands.zig`, `keymap.zig`, `actions.zig`, `editors.zig`)

**Files:**
- Modify: `src/commands.zig` (add `.cursor_undo`, `.column_select_up`, `.column_select_down`, `.column_select_left`, `.column_select_right`; update hotkey strings & zh names)
- Modify: `src/input/keymap.zig` (apply approved §5.7 keymap table + update `keymap.zig` unit tests)
- Modify: `src/widgets/editors.zig` (`systemKeyFallback` coordination with `keymap` for Alt/Ctrl+Alt/Ctrl+Shift+Alt combos)
- Modify: `src/actions.zig` (dispatch `.cursor_undo` & `.column_select_*`, keep pane focus clean)
- Test: `src/input/keymap.zig`, `src/test_main.zig`

**Interfaces:**
- Consumes: Task 2 `cursorUndo`; Task 6 cursor creation / occurrences; Task 8 (or forward-declared method stub implemented in Task 8) `columnSelectStep`
- Produces: Complete `[editors]` keymap matching §5.7 (`Tab`, `Shift+Tab`, `Ctrl+Shift+L`, `Ctrl+Alt+Up/Down`, `Ctrl+Alt+Shift+Arrows`, `Ctrl+U`, `Ctrl+Shift+K`, `Shift+Alt+A`, retaining `Ctrl+Y`/`Ctrl+K`/`Ctrl+Shift+U` & chords)

- [ ] **Step 1: Write failing keymap mapping & `WM_SYSKEYDOWN` routing tests in `src/input/keymap.zig`**

Test that `[editors]` maps:
- `Tab` -> `.indent_or_go_to_next_tabstop`, `Shift+Tab` -> `.unindent` (while `[palette]`/`[dialog]` keep `.focus_next_ui_element`)
- `Ctrl+Shift+L` -> `.select_all_occurrences`
- `Ctrl+Alt+Up/Down` -> `.create_cursor_above/below` (alongside `Alt+Shift+Up/Down`)
- `Ctrl+Alt+Shift+Up/Down/Left/Right` -> `.column_select_up/down/left/right`
- `Ctrl+U` -> `.cursor_undo`, `Ctrl+Shift+U` -> `.change_case_cycle`
- `Ctrl+Shift+K` -> `.delete_line`, `Shift+Alt+A` -> `.toggle_block_comment`

- [ ] **Step 2: Run tests to verify failure**

Run: `zig build test`
Expected: FAIL.

- [ ] **Step 3: Add new `CommandId`s, update `editors_defaults`, dispatch actions cleanly, and check `WM_SYSKEYDOWN`/`systemKeyFallback`**

Verify `Alt+Shift+Arrows` / `Ctrl+Alt+Arrows` / `Ctrl+Alt+Shift+Arrows` / `Shift+Alt+A` do not double-fire or leak characters via `systemKeyFallback` or `WM_CHAR`. Stub `columnSelectStep` cleanly in `viewport.zig` / `editor.zig` or order Task 8 immediately after so compilation stays green at Task 7 completion! (Implement `Editor.columnSelectStep` helper cleanly or integrate step logic directly so Task 7 passes `zig build test`).

- [ ] **Step 4: Run tests to verify Task 7 passes cleanly**

Run: `zig build test`
Expected: PASS.

---

### Task 8: Mouse / Middle-Mouse Column Box Selection, Viewport-Culled Rendering, IME & Status Bar

**Files:**
- Modify: `src/app.zig` (`WindowChrome.drag_mode`, `col_drag_anchor_line`, `col_drag_anchor_x`)
- Modify: `src/widgets/mod.zig` (allow `.mouse_middle` alongside `.mouse_left` to reach `editors`)
- Modify: `src/widgets/editors.zig` (`mouseDown`, `mouseDoubleClick`, `mouseMove`, `mouseUp`, `mouseLeave`)
- Modify: `src/viewport.zig` (`xToLineByte`, `lineByteToX`, `columnSelectStep`, `ensureCursorVisible` on `focusCursor()`)
- Modify: `src/paint/pane.zig` (binary-searched viewport-culled cursor/selection rendering across `allCursors()`, blank-line selection indicator sliver, active cursor lines highlight)
- Modify: `src/paint/caret.zig` (anchor `caretOrigin` & `syncImePos` to `focusCursor()`)
- Modify: `src/paint/chrome.zig` (status bar single-cursor selection vs `+N cursors`)
- Test: `src/test_main.zig`, `src/test_render.zig`

**Interfaces:**
- Consumes: Task 1–7 (`Editor` cursor collection, `ColumnBoxState`, `focusCursor`, `primary`, `pushCursorHistory`)
- Produces: Complete mouse multi-cursor & column box workflows + `O(visible rows)` multi-cursor D2D/GDI+ rendering

- [ ] **Step 1: Write failing mouse/column-box & >64 cursor pixel render tests**

1. In `src/test_main.zig`:
   - `"Alt+Click adds and toggles cursors; Alt+DoubleClick adds word; Middle-Mouse Drag & Shift+Alt+Drag build ragged column box"`
   - `"Ctrl+Alt+Shift+Arrow keyboard box selection crosses short lines cleanly remembering anchor X"`
2. In `src/test_render.zig`:
   - `"multi-cursor rendering supports >64 cursors (80 visible+offscreen) without cap and renders blank-line selections"`
   - `"syncImePos follows focusCursor rather than stale cursor 0"`

- [ ] **Step 2: Run tests to verify failure**

Run: `zig build test; zig build test-render`
Expected: FAIL.

- [ ] **Step 3: Implement mouse workflows, `xToLineByte`/`columnSelectStep`, culled `paint/pane.zig`, `caret.zig`, `chrome.zig`**

- In `widgets/mod.zig:119`: allow `.mouse_left` and `.mouse_middle`.
- In `editors.zig`: implement `Alt+Click` (add vs toggle-remove when hitting existing cursor if `cursorCount() > 1`), `Alt+Click+Drag` (extend only newly added cursor), `Alt+DoubleClick` (add word selection), `Shift+Click` (extend primary anchor), `Shift+Alt+Click/Drag`, and `Middle-Mouse Drag` (`.column_box`) with balanced `setCapture`/`releaseCapture` on `mouseUp`.
- In `viewport.zig`: implement `lineByteToX` / `xToLineByte` using renderer text metrics (`measureText` / `measurePrefixBytes` on monospace & mixed CJK lines), `columnSelectStep` driving `ColumnBoxState`, and `ensureCursorVisible` targeting `focusCursor()`.
- In `paint/pane.zig`: replace `[64]CursorPos` completely with sorted slice `allCursors()` binary-searched to visible line range, draw blank-line sliver (`~0.5 * char_advance`) inside multi-line selections, render all visible carets cleanly.

- [ ] **Step 4: Run full verification gates**

Run: `.\tools\check_layers.ps1; zig build test; zig build test-render`
Expected: PASS (exit 0 on layer checks, 100% unit/integration/render tests pass with zero leaks).
