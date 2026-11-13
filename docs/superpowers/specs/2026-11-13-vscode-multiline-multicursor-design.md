# Design Spec: VS Code-Style Multi-Line & Multi-Cursor Editing for focusZ

- **Date:** 2026-11-13
- **Status:** Final Draft (Builder Check Resolved — Pending User Approval)
- **Chosen Approach:** Approach 1 — Unified Dynamic Multi-Cursor Core Refactor

---

## 1. Intent & Background

`focusZ` currently contains early multi-cursor scaffolding (`src/editor/multicursor.zig`, `src/editor/linops.zig`), largely modeled after subsets of Focus editor, plus an `extra_cursors` side-car list alongside a single primary `cursor`/`anchor`/`desired_col` triple on `Editor`. In practice, multi-line and multi-cursor workflows break or diverge from VS Code expectations across nearly every layer:

1. **Split Cursor State & Stack Caps:** Primary cursor fields (`Editor.cursor`, `Editor.anchor`, `Editor.desired_col`) live separately from `Editor.extra_cursors`. Core algorithms copy everything into fixed `[64]CursorPos` stack arrays (`mergeCursors`, `insertTextMulti`, `deleteAtAllCursors`, `moveAllVertical`, `alignCursors`, and `src/paint/pane.zig:423`), capping multi-cursor edits/rendering at 64 and losing state when any command only mutates `self.cursor`.
2. **Broken Selection Merge & Cursor Spawning:** `mergeCursors` only deduplicates exact byte positions, leaving overlapping or touching selections unmerged (`[s1, e1)` vs `[s2, e2)`), which causes text corruption on multi-cursor insert/delete. `createCursorRelative` (`Alt+Shift+↑/↓`) always calculates from `self.cursor`, preventing repeated presses from extending beyond 2 cursors. `addCursorsToLineEnds`/`Starts` leave the original primary cursor in place as a stray cursor.
3. **Single-Cursor Fallthrough Across Navigation, Editing, Auto-Close & Clipboard:** Horizontal/vertical navigation (`moveLeft`, `moveRight`, `moveUp`, `moveDown`, `moveUpVisual`, `moveDownVisual`, `moveHome`, `moveEnd`, word jumps, bracket jump), word/line deletions, `handleAutoClose`, `insertNewlineAutoIndent`, `doCopy`/`doCut`/`doPaste`, `toggleBlockComment`, `newLineBelow`/`Above`, and `swapSelections` operate only on `self.cursor`.
4. **Undo/Redo Destroys Cursors:** `undo()` and `redo()` in `src/editor/undo.zig` store only a single `CursorPos` (`cursor_before`/`cursor_after`) on `Edit` and call `clearExtraCursors()`. There is also no cursor-only undo (`Ctrl+U`).
5. **Line Ops & Multi-Line Semantics:** `joinLines` / `joinLinesTight` ignore selection spans; `indentLines` / `unindentLines` / `toggleComment` discard extra cursors and misplace selection bounds; `selectLine` (`Ctrl+L`) replaces instead of extending downwards.
6. **Mouse & Column Selection Gaps:** `mouseDown` and `mouseDoubleClick` in `src/widgets/editors.zig` unconditionally clear extra cursors; `widgets/mod.zig` rejects non-left mouse buttons (blocking middle-mouse drag); there is no `Alt+Click`, `Alt+DoubleClick`, `Alt+Click+Drag`, `Shift+Alt+Drag`, `Middle-Mouse Drag`, or keyboard column/box selection (`Ctrl+Shift+Alt+Arrows`).
7. **Keybinding Conflicts & Shadowing:** `plain(.tab, .focus_next_ui_element)` in `keymap.zig` shadows `Tab` indent; Focus legacy bindings conflict with VS Code defaults on `Ctrl+Shift+L`, `Ctrl+Alt+↑/↓`, `Ctrl+U`, `Ctrl+Shift+K`, and `Shift+Alt+A`.

Approach 1 replaces the split primary + `extra_cursors` + `[64]`-capped design with a single dynamic unified multi-cursor architecture targeting VS Code editing semantics while keeping single-cursor paths zero-allocation and preserving `focusZ` architectural invariants.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- **Unified Multi-Cursor Core:** Every cursor operation (navigation, selection, typing, auto-close, auto-indent, line operations, clipboard, undo/redo) works identically on 1 cursor or `N` cursors up to a safety limit of `max_cursors = 10_000` (matching VS Code), with no 64-cursor stack ceiling.
- **Full VS Code Multi-Line Editing:** Multi-line indentation (`Tab` on multi-line selection / `Ctrl+]`), unindentation (`Shift+Tab` / `Ctrl+[`) keeping selections intact across lines, extending line selection (`Ctrl+L`), spanning multi-line `Ctrl+J` join, deduplicated line operations (`deleteLine`, `duplicateLines`, `moveLines`, `toggleComment`, `newLineBelow`, `newLineAbove`, `sortLines`), and `Shift+Alt+I` / `Ctrl+Shift+Alt+I` multi-line cursor splitting.
- **VS Code Cursor Creation, Word Matching & Column Box Selection:** Repeatable `Ctrl+Alt+↑/↓` (and Focus `Alt+Shift+↑/↓`), `Ctrl+D` with wrap-around + skip last occurrence + `Ctrl+Shift+L` select all occurrences, `Alt+Click` toggle/add/drag, `Alt+DoubleClick`, `Shift+Alt+Drag`, `Middle-Mouse Drag`, and `Ctrl+Shift+Alt+Arrows` rectangular box selection across ragged lines and tabs/CJK.
- **Multi-Cursor Undo, Redo, & Cursor Undo (`Ctrl+U`):** `Ctrl+Z` / `Ctrl+Shift+Z` restores all cursors and selections cleanly across single and sibling panes; `Ctrl+U` steps backward through cursor transitions without altering text.
- **Smart Multi-Cursor Clipboard:** Multi-cursor copy/cut concatenation with same-line empty-caret dedup, VS Code empty-selection whole-line copy/cut/paste-above, and 1-to-1 line distribution on paste when clipboard line count matches cursor count.
- **Scalable Rendering & IME Alignment:** Dynamic viewport-culled multi-cursor/selection rendering in `paint/pane.zig`, visible blank-line selection indicators, IME anchored to the active focus cursor, and accurate status bar indicators.

### Non-Goals
- **Editor Snippets / Tabstops (`$1`, `$2`)**: `Tab` performs tab-indent / multi-line indent rather than a snippet engine.
- **Per-Buffer `\t` Tab-Mode & Renderer Tabstop Overhaul**: `focusZ` currently uses spaces-only indentation (`Editor.indent_unit = "    "`, `config.zig` only parses `tab_size`, renderers hardcode `\t` stop to `4 * font_size_px`). Adding a per-buffer `insert_spaces: bool` setting or rewriting D2D/GDI+ `\t` tab-stop widths is out of scope; `Tab` uses space-based indentation parameterized by `painter.tab_size` (`1..64`).
- **Brace-Pair Enter Expansion (`{|}` -> `{\n    |\n}`)**: `src/editor/edit.zig` currently performs leading-whitespace auto-indent only; `{|}` middle-line splitting on `Enter` is out of scope.
- **VS Code Find Widget Regex Multi-Cursor Replace UI**: Overlay Find/Replace remains separate (`overlay.zig` continues replacing via buffer replace; existing find-widget clear behavior stays consistent).
- **Sub-character / Virtual Space Beyond Line End for Empty Carets**: Box selection tracks an internal desired visual X coordinate across short/empty lines during the active box gesture, but once finalized, carets live at valid UTF-8 byte offsets within each line (`<= line_end`), rather than storing permanent virtual-space offsets after EOF/EOL on normal typing.
- **Multi-pane Synchronized Cursors Sharing One Keyboard Input Across Separate Files**: Cursors belong per `Editor` (pane view), while sibling panes sharing the same `Buffer` still migrate cleanly via `EditNotification`.

### Anti-Goals
- **No Split-Brain Cursor Fields:** We will NOT keep mirrored `Editor.cursor` / `Editor.anchor` / `Editor.extra_cursors` fields alongside the new list; compile-time removal eliminates silent single-cursor regressions.
- **No Unbounded Rendering Loops:** Do not iterate all 10,000 cursors linearly per row in `drawPaneBody`; render only cursors intersecting visible rows via binary search.
- **No Layer Violations:** Keep `src/input/`, `src/platform/`, `src/render/`, `src/widgets/` free of disallowed upward imports (`tools/check_layers.ps1`).

---

## 3. Constraints & Architectural Invariants

1. **Infallible `Editor.init(alloc, buf) Editor` & Zero Overhead in Single-Cursor Mode:**
   - Over 60 call sites and tests invoke `Editor.init(allocator, buffer)` without error handling. `Editor` must remain infallibly constructible and leak-free with `std.testing.allocator` even when never promoted to multi-cursor.
   - Single-cursor edits (`cursorCount() == 1`) must perform **zero heap allocations** for cursor state or undo `CursorSnapshot` records.
2. **UTF-8 Codepoint Boundaries & Line Ending Preservation:**
   - Every cursor and anchor must stay snapped to a valid UTF-8 codepoint start and never split CRLF (`\r\n`). Note existing `LineCol` conversions treat line contents without trailing `\n`/`\r\n`.
3. **Layer Boundaries (`tools/check_layers.ps1`):**
   - `src/editor/` and `src/editor.zig` must remain pure buffer/editor state (zero Win32, D2D, `App`, or widget imports).
   - `src/input/` must never import `app.zig`, `paint.zig`, or `widgets/`.
   - `src/viewport.zig` owns layout geometry, pixel-to-line/col hit testing, and visual line wrapping (`line_wrap`), bridging `App`/`Renderer` measurements cleanly.
4. **Atomic OOM-Safe Editing & Undo:**
   - Multi-cursor edits that allocate scratch arrays or multi-cursor `CursorSnapshot` slices must pre-allocate/reserve BEFORE mutating `Buffer`, preventing partial buffer mutations with broken undo entries.
5. **Sibling Pane Isolation (`EditNotification`):**
   - Any mutation to a shared `Buffer` in Pane A emits `EditNotification` records flushed in `afterEdit`. Pane B's cursors, undo/redo `CursorSnapshot` positions, and `cursor_history` must migrate accurately across insert, delete, and `full_replace`, followed by `mergeCursors()` on Pane B if deletions collapsed multiple sibling cursors onto the same offset.

---

## 4. Approaches Considered

- **Approach 1: Unified Dynamic Multi-Cursor Core Refactor (Selected)**
  - Replace `cursor`/`anchor`/`desired_col` + `extra_cursors` with one ordered, normalized cursor collection inside `Editor`, remove all `[64]` caps, upgrade `Edit` undo/redo records and `EditNotification` migration to full cursor snapshots, add a linear `O(N)` multi-cursor edit harness, upgrade all motions/line ops/auto-close/clipboard/mouse/column-box flows, and remove `Tab` / keybinding collisions.
  - *Trade-off:* Touches direct `.cursor`/`.anchor` call sites (~22 files, largely tests and single-cursor helpers) and removes split fields. Gives clean compile-time assurance that zero stale single-cursor assumptions slip through.
- **Approach 2: Incremental Bugfixes Over Existing `extra_cursors` + `[64]` Design**
  - Rejected: Perpetuates split-brain bugs between `self.cursor` and `extra_cursors`, keeps destructive undo (`clearExtraCursors`), leaves `[64]` caps or ad-hoc heap arrays in dozens of functions, and requires duplicating primary-vs-extra logic in every new VS Code feature.

---

## 5. Detailed Design

### 5.1 Core Cursor Model (`src/editor.zig`)

#### Data Types
Update file-level `CursorPos` and introduce `CursorSnapshot`:

```zig
pub const max_cursors: usize = 10_000;

pub const CursorPos = struct {
    cursor: usize = 0,
    anchor: usize = 0,
    desired_col: usize = 0, // byte/visual target col within line; preserved across short lines
    seq: u64 = 0,           // monotonic creation/touch sequence for "last added" tracking

    pub fn start(self: CursorPos) usize { return @min(self.cursor, self.anchor); }
    pub fn end(self: CursorPos) usize { return @max(self.cursor, self.anchor); }
    pub fn isEmpty(self: CursorPos) bool { return self.cursor == self.anchor; }
    pub fn isReversed(self: CursorPos) bool { return self.cursor < self.anchor; }
};

pub const CursorSnapshot = struct {
    primary_index: usize = 0,
    focus_index: usize = 0,
    one: CursorPos = .{},
    many: []CursorPos = &.{}, // owned by Editor.allocator when len >= 2; empty when len == 1
};
```

#### Unified Storage on `Editor`
Remove `cursor`, `anchor`, `desired_col`, `extra_cursors`, and `cursor_overflow` fields from `Editor`. Replace with private canonical fields:

```zig
inline_primary: [1]CursorPos = .{.{}},
cursors_buf: std.ArrayList(CursorPos) = .empty, // invariant: len == 0 (single mode in inline_primary) OR len >= 2
primary_index: usize = 0,                       // VS Code "primary" cursor kept on Esc
focus_index: usize = 0,                         // cursor revealed by viewport/IME (tracks latest added when spawning)
next_cursor_seq: u64 = 1,
cursor_limit_hit: bool = false,                 // replaces cursor_overflow when hitting max_cursors (10,000)
cursor_history: std.ArrayList(CursorSnapshot) = .empty, // bounded stack (cap 256) for Ctrl+U cursor undo
col_sel: ?ColumnBoxState = null,                // active keyboard/mouse rectangular box anchor state
word_match_whole: ?bool = null,                 // whether active Ctrl+D cycle started from empty caret -> whole-word mode
```

#### Storage & Ordering Invariants
1. **Invariant 1 (`len != 1` in `cursors_buf`):**
   - `allCursors(self: *const Editor) []const CursorPos` returns `&self.inline_primary` when `self.cursors_buf.items.len == 0`, else `self.cursors_buf.items`.
   - Thus `allCursors().len >= 1` ALWAYS holds, `Editor.init()` performs zero allocations, and collapsing to 1 cursor writes into `inline_primary[0]`, clears `cursors_buf` retaining capacity, and resets `primary_index = 0`, `focus_index = 0`.
2. **Invariant 2 (Sorted Ascending Document Order):**
   - After every cursor-mutating API (`setCursors`, `addCursor`, `normalizeCursors`), `allCursors()` is sorted ascending by `(start(), end())`.
3. **Invariant 3 (Exact VS Code Selection Merge Rule in `normalizeCursors`):**
   Sort ascending by `(start(), end())` and scan adjacent normalized cursors `a` (`[s1, e1]`) and `b` (`[s2, e2]`):
   - Merge `a` and `b` iff:
     1. `s2 < e1` (strict range intersection), **OR**
     2. `s2 == e1 and (a.isEmpty() or b.isEmpty())` (two empty carets at identical byte `p == p`, or an empty caret sitting on the boundary of a range).
   - **Critical Non-Merge Case:** If BOTH `a` and `b` are non-empty and `s2 == e1` (e.g., `Ctrl+D` selecting two adjacent `"ab"` occurrences in `"abab"` -> `[0, 2)` and `[2, 4)`), they **MUST NOT** merge!
   - When merging `a` and `b`:
     - Range becomes `[s1, @max(e1, e2)]`.
     - If one was primary, merged inherits primary; similarly for `focus`. Direction (`anchor`/`cursor` orientation) and `desired_col` come from the primary cursor if present among `{a, b}`, else the one with higher `seq`.
     - `seq = @max(a.seq, b.seq)`.
4. **Infallible & Clean Accessor API (Migration Path):**
   - Read-only single-cursor readers: `ed.primary()` (VS Code primary / Esc survivor), `ed.focusCursor()` (viewport scroll & IME caret target), `ed.cursorCount()`, `ed.isMultiCursor()`.
   - Single-cursor setters for jumps/tests/modal pickers: `ed.setSinglePos(pos)` (`anchor = cursor = pos`, updates `desired_col` or zero-variant `setSingle(pos, anchor, desired_col)`), `ed.setSingleSelection(anchor, cursor)`.
   - Multi-cursor builders: `ed.addCursor(cp, make_focus: bool) !void`, `ed.setCursors(slice, primary_idx, focus_idx) !void`, `ed.clearExtraCursors()` (collapses to `primary()` and resets `col_sel`/`word_match_whole`).
   - All existing callers referencing `.cursor` / `.anchor` / `.desired_col` / `.extra_cursors` (~22 files; verified by compiler error on field removal) either update to multi-cursor iteration or explicitly call `primary()` / `focusCursor()` / `setSingle*()`.

---

### 5.2 Multi-Cursor Undo, Redo, & Cursor Undo (`src/editor/undo.zig`, `src/editor_manager.zig`)

#### Upgraded `Edit` Structure
Replace `cursor_before: ?CursorPos` and `cursor_after: ?CursorPos` on `Edit` with:
```zig
cursors_before: ?CursorSnapshot = null,
cursors_after: ?CursorSnapshot = null,
```
- **Memory & Ownership:**
  - Single-cursor `CursorSnapshot` stores `many = &.{}` (zero heap allocations).
  - Multi-cursor `CursorSnapshot` allocates `many: []CursorPos` using `self.allocator` ONCE for `before` (on the first entry of a group) and ONCE for `after` (on the latest entry when closing the group).
  - `freeEdit` / `clearUndoRedo` / `clearRedo` / `capLedger` / `deinit` must free non-empty `many` slices in `cursors_before` and `cursors_after`. Moving entries between `undo_stack` and `redo_stack` transfers ownership without reallocation.
- **OOM-Safe Capture Protocol:**
  - `beginUndoGroup()` reserves/captures `pending_before: ?CursorSnapshot` upfront before mutating `Buffer`. Also pre-allocates scratch capacity so `endUndoGroup()` cannot leave an inconsistent half-edited buffer.
  - If `checkForeignDrift()` fires inside `undo.zig` (sibling modified buffer unexpectedly without notification), clear redo/stale snapshots safely.
- **Restoring Multi-Cursor State Immediately on `undo()` / `redo()` (VS Code Single-Step Semantics):**
  - Replace Focus's two-phase undo/redo (where pressing `Ctrl+Z`/`Ctrl+Shift+Z` while cursors moved away only jumped cursors back without mutating text on the 1st press) with **VS Code immediate one-press undo/redo**, now that `Ctrl+U` (`.cursor_undo`) handles cursor-only state jumps cleanly.
  - Remove `self.clearExtraCursors()` calls from `undo()` and `redo()`.
  - Every `Ctrl+Z` / `Ctrl+Shift+Z` immediately reverts/reapplies the top undo/redo group and restores `applySnapshot(snapshot)` (setting all cursors, `primary_index`, `focus_index`, clamping to `buf.len` & UTF-8 codepoint boundaries, then `normalizeCursors()`, resetting `word_match_whole`/`col_sel`).
  - Push pre-undo cursor state to `redo` `Edit` entries cleanly so `Ctrl+Z` -> `Ctrl+Shift+Z` round-trips 100% of cursors and selections!
  - Update the existing two-phase integration test (`src/test_main.zig:920-992`) to verify single-press immediate undo/redo with full cursor restoration plus `Ctrl+U` cursor undo.

#### Cursor Navigation / Selection Undo (`Ctrl+U` — `cursor_undo`)
- Maintain `cursor_history: std.ArrayList(CursorSnapshot)` (bounded FIFO/stack of max 256 snapshots) on `Editor`.
- Record a snapshot BEFORE commands that change cursor topology or perform discrete cursor jumps/selections (`Alt+Click`, `Ctrl+D`, `Ctrl+Shift+L` select all occurrences, `Alt+Shift+Arrows`, `Ctrl+Alt+Arrows`, `Shift+Alt+I`, mouse click/drag start, `SelectAll`, `Esc` collapse, word/file jumps, `Ctrl+L`), coalescing consecutive identical cursor states.
- `cursorUndo()` pops the most recent differing `CursorSnapshot`, clamps/snaps to valid codepoints, applies it via `applySnapshot`, leaves the buffer undo stack intact, and does NOT push back onto `cursor_history`.

#### Sibling Pane `EditNotification` Synchronization (`src/editor_manager.zig`)
- Upgrade `shiftLedger` to call `migrateSnapshot(buf, *CursorSnapshot, notif)` on both `cursors_before` and `cursors_after`.
- Upgrade `applyEditNotification` to migrate every cursor in `e.allCursors()`, migrate every snapshot inside `e.cursor_history`, clear `e.col_sel = null`, and finish with `e.normalizeCursors()` so sibling deletions merging two cursors never create duplicate cursors.
- Update `copyEditorCursor` / pane duplication (`editor_manager.zig:59-61`) to clone the full cursor set (not just single `.cursor`/`.anchor`) when duplicating an editor pane.

---

### 5.3 Linear `O(N)` Multi-Cursor Edit Harness, Auto-Close & Clipboard

#### Generic `applyEditAcrossCursors` (`src/editor/multicursor.zig`)
Because `Editor` maintains strictly non-overlapping cursors sorted ascending `[c_0, ..., c_{N-1}]`:
1. **Pre-allocate before Buffer mutation:** Allocate per-cursor edit descriptors `deltas: []isize` and `local_cursors: []CursorPos` (or stack buffer for `<= 64`, heap `allocator` above 64 up to `max_cursors`), plus capture `before` `CursorSnapshot`.
2. **Wrap in a Single Undo Group:** Call `beginUndoGroup()` .. `endUndoGroup()`.
3. **Pass 1 (Descending Index `i = N - 1 .. 0`):**
   - For cursor `c_i` at its current pre-edit offset (guaranteed valid because all earlier edits happened at indices `> i`, i.e., byte offsets `>= c_i.end()`!):
     - Compute edit `(del_start, del_end, insert_slice, new_local_cursor, new_local_anchor, new_desired_col)`.
     - Call `deleteRangeRecorded(del_start, del_end)` (when `del_end > del_start`) and `insertAt(del_start, insert_slice)` (when `insert_slice.len > 0`), emitting undo records with the shared `group`.
     - Record `deltas[i] = @as(isize, @intCast(insert_slice.len)) - @as(isize, @intCast(del_end - del_start))` and store post-edit `(local_cursor, local_anchor, desired_col)`.
4. **Pass 2 (Ascending Index `i = 0 .. N - 1`, Cumulative Delta Adjustment):**
   - Maintain `cum_delta: isize = 0`.
   - For each `i`: shift `local_cursors[i].cursor` and `local_cursors[i].anchor` by `cum_delta`, then update `cum_delta += deltas[i]`.
5. **Finalize:** Write back `local_cursors`, call `normalizeCursors()` (merging any cursors that collapsed onto the same position, e.g., backspace/delete-all reaching same spot), and end undo group (storing `cursors_after`).

#### Operations Using the Harness
- **Typing / Replacement (`insertText`)**: Uniform `insert_slice = text` replacing each cursor's `[start, end)`. Updates each cursor's `desired_col` to its new column.
- **Newline Auto-Indent (`insertNewlineAutoIndent`)**: Preserves existing leading-whitespace-only behavior (`src/editor/edit.zig:36-54`), lifted into `applyEditAcrossCursors` so each cursor `i` independently copies leading `' '` / `'\t'` from `c_i.start()`'s line up to its column and inserts `"\n" ++ line_indent_i`.
- **LSP Auto-Completion Integration (`src/lsp/manager.zig`)**:
  - Replace all direct `.cursor` accesses in `src/lsp/manager.zig` (`getWordBeforeCursor` / `requestCompletion` / `requestDefinition` / popup placement) with `editor.focusCursor()` / `editor.primary()` (and `setSinglePos` on goto-definition).
  - Refactor `acceptCompletion` onto `applyEditAcrossCursors`: each cursor `c_i` independently resolves its own preceding word prefix `[word_start_i, c_i.cursor)` and replaces it with `label` inside one undo group so accepting a completion updates every cursor cleanly. While `a.compl_open` is true, `Tab`/`Enter`/`Esc` still go to completion first (pressing `Esc` closes completion before a second `Esc` collapses extra cursors).
- **Auto-Close (`editor_manager.handleAutoClose`)**:
  - Run per-cursor evaluation across all `N` cursors inside one undo group:
    - **Typing opener `(`, `[`, `{`, `"`, `'`, `` ` ``:**
      - If cursor `i` has a non-empty selection: wrap `open ++ sel ++ close` and set selection back to the inner range `[start + open.len, end + open.len)`!
      - If cursor `i` is empty and next character allows auto-close (whitespace/closing delimiter/punctuation/EOF, and quote balance/word check passes): insert `open ++ close` with caret between them (`start + open.len`). Otherwise insert `open`.
    - **Typing closer `)`, `]`, `}`, `"`, `'`, `` ` ``:**
      - If cursor `i` is empty and immediate next byte matches `closer`: advance cursor past `closer` (`delta = 0`, no buffer edit!). Otherwise replace/insert `closer`.
    - **Backspace between empty auto-pair (`(|)` / `['|']` etc.):**
      - For any cursor `i` that is empty with opener immediately left and matching closer immediately right: delete `[pos - open.len, pos + close.len)`. Any other cursor in the same batch executes normal 1-codepoint/selection backspace!
- **Deletions (`backspace`, `deleteForward`, `deleteWordLeft`, `deleteWordRight`, `deleteToLineStart`, `deleteToLineEnd`, `cutToLineStart`, `cutToLineEnd`)**:
  - Each cursor with a selection deletes `[start, end)`; each empty cursor deletes back/forward by 1 codepoint (or CRLF pair as unit on `\r\n`!), word boundary (`by_character_type` / `through_word`), or line start/end boundary, inside Pass 1 + Pass 2 + `normalizeCursors()`.
- **`alignCursors` (`Alt+A`)**:
  - Remove `[64]` stack array; align using dynamic heap buffers in Pass 1 + Pass 2 descending order within one undo group.

#### Multi-Cursor Clipboard (`src/editor_manager.zig`)
Store small metadata on `EditorManager` / `ClipboardMeta`: `last_copy_text: []u8`, `last_copy_segments: [][]u8`, `last_copy_whole_line: bool`.
- **Copy (`Ctrl+C`) & Cut (`Ctrl+X`):**
  1. Walk sorted `cursors[0..N]`:
     - If cursor `i` has a non-empty selection: extract `[start, end)` segment.
     - If cursor `i` is empty (`cursor == anchor`): VS Code whole-line copy/cut behavior — extract the cursor's entire line including line ending (`line_start .. next_line_start`, normalizing last-line newline handling cleanly). **Deduplicate:** if multiple empty cursors sit on the same line, only emit that line ONCE!
  2. Set `whole_line_flag = (all emitted items came from empty-caret whole-line expansion)`.
  3. Join segments with the buffer's EOL (`"\r\n"` or `"\n"`) when combining distinct non-empty selections, write to OS clipboard, and cache `(last_copy_text, last_copy_segments, whole_line_flag)`.
  4. For Cut: execute deletion across all collected segments/whole-lines via `applyEditAcrossCursors` in one undo group!
- **Paste (`Ctrl+V`):**
  1. Read OS clipboard UTF-8 text (normalize `\r\n`? No, preserve buffer/paste conventions when inserting whole text; normalize `\r\n` -> `\n` only when checking line counts).
  2. Determine distribution mode for `N = editor.cursorCount()`:
     - **Case A (Internal exact match):** If `clipboard_text == last_copy_text` and `last_copy_segments.len == N` (`N > 1`): distribute `last_copy_segments[i]` to cursor `i`!
     - **Case B (External line-count match, `N > 1`):** Split `clipboard_text` on `'\n'` (stripping optional `'\r'` cleanly): if exact line count `== N`, OR if `clipboard_text` ends with a single trailing newline (e.g., Windows/Excel column copy `"a\r\nb\r\n"`) leaving `N` non-empty/meaningful segments (`lines.len == N + 1 and lines[N].len == 0`): distribute line `i` to cursor `i`!
     - **Case C (Single cursor whole-line paste, `N == 1` & internal `whole_line_flag` match):** VS Code whole-line paste — insert the copied line at `line_start` **above** the cursor's current line while preserving the cursor's column offset!
     - **Case D (Fallback):** Paste the entire clipboard text at every cursor `0..N-1`.

---

### 5.4 Multi-Line & Line-Wise Operations (`src/editor/linops.zig`)

#### Line-Interval Extraction Rule (VS Code Exact)
Helper `collectMergedLineSpans(ed, buf, alloc) ![]LineSpan`:
- For each cursor `c`:
  - `s_byte = c.start()`, `e_byte = c.end()`.
  - `start_line = buf.byteToLineCol(s_byte).line`.
  - `end_lc = buf.byteToLineCol(e_byte)`.
  - **Trailing Col-0 Exclusion Rule:** If `e_byte > s_byte` and `end_lc.line > start_line` and `end_lc.col == 0`, set `end_line = end_lc.line - 1` (so triple-clicking or `Ctrl+L` ending right after `\n` does NOT include the untouched line below!). Otherwise `end_line = end_lc.line`.
- Sort and merge overlapping/adjacent intervals (`next.start <= prev.end + 1` where adjacent touching ops should share one block vs stay distinct — note for `indent`/`comment`/`deleteLine`, merging overlapping intervals `[s1, e1]` and `[s2, e2]` where `s2 <= e1` prevents operating twice on the same line!).

#### Multi-Line Operation Semantics
1. **`Tab` (`indent_or_go_to_next_tabstop`), `Ctrl+]` (`indent`), `Shift+Tab` / `Ctrl+[` (`unindent`):**
   - Parameterize indentation around `tab_size: usize = a.painter.tab_size` (`1..64`, clamped dynamically rather than `app.tab_size_spaces()`'s limited `1/2/3/8` switch, with `Editor.indent_unit = "    "` remaining the default for headless `Editor`-only unit tests).
   - **`Tab`:**
     - If **any** cursor spans multiple lines (`cursor_start_line != cursor_end_line`, or `Ctrl+]` explicit `indent` command even on single line / empty caret): run **`indentLinesWithWidth(buf, tab_size)`** across all deduplicated spanned lines!
     - Otherwise (all cursors on single line, either empty or single-line selection): insert `tab_size - (char_col % tab_size)` ASCII spaces at each cursor (column counted in UTF-8 characters / visual tab columns from line start up to `c_i.start()`, replacing any single-line selection) via `applyEditAcrossCursors`!
   - **`Shift+Tab` / `Ctrl+[` (`unindent`):** Always unindents up to `tab_size` columns of leading indentation from every deduplicated spanned line across all cursors (`unindentLinesWithWidth`).
   - **Selection & Cursor Preservation:**
     - When inserting `k` indent bytes at `line_start` of line `L`: shift any cursor endpoint `(anchor or cursor)` on line `L` by `+k` **except** if that endpoint sits at `col == 0` of a multi-byte selection `[line_start, ...)` whose range spans `L` (keeps whole-line selections anchored cleanly at column 0 of the first indented line!).
     - When removing `k` indent bytes from `line_start` of line `L`: shift endpoints at `byte >= line_start + k` by `-k`, clamping endpoints inside `[line_start, line_start + k)` to `line_start`.
2. **`toggleComment` (`Ctrl+/`)**:
   - Deduplicate lines across all cursors (using line-span rule above). Determine majority toggle state: if ALL non-blank covered lines already start with line comment prefix (after leading indent), uncomment all covered lines; otherwise comment all non-blank lines aligned at the **minimum common leading indentation** across each merged span (VS Code behavior!) and preserve cursor/selection offsets!
3. **`toggleBlockComment` (`Shift+Alt+A`)**:
   - Operate on **each cursor** individually in Pass 1 + Pass 2 inside one undo group: if selection (or inner token) starts with `/*` and ends with `*/`, unwrap them; otherwise wrap `/*` .. `*/` keeping inner text selected.
4. **`joinLines` (`Ctrl+J`) & `joinLinesTight` (`Ctrl+Shift+J`)**:
   - For each cursor in descending order:
     - If selection spans multiple lines (`end_lc.line > start_line`): exclude a trailing col-0 line only when `(end_lc.line - start_line) >= 2` (so `Ctrl+L` selecting 2+ whole lines joins only those lines, while selecting from line `L` down to col 0 of `L+1` still joins `L` and `L+1`). For single-line/empty cursor on line `L`, join `L` and `L + 1`.
     - Replace each newline + leading horizontal whitespace on the next joined line with `" "` (or `""` for tight join), merging cursors cleanly if joined lines overlap!
5. **`duplicateLinesBelow` (`Ctrl+Shift+D`), `deleteLine` (`Ctrl+Shift+K`), `deleteLineAndGoUp`, `moveLines` (`Alt+Up/Down`), `sortLines`:**
   - Merge overlapping line intervals across all cursors (`[s_k, e_k]`).
   - Apply transforms in **descending line-block order** inside ONE undo group:
     - **`duplicateLinesBelow`**: Duplicate block `[s_k, e_k]` immediately below `e_k`, and update all cursors that belonged to block `k` to mirror onto the duplicated lines (keeping relative line & column!).
     - **`deleteLine` / `deleteLineAndGoUp`**: Delete each unique covered block `[s_k, e_k]`, place 1 cursor per deleted block at `(min_line_k, clamped_col)` (or `-1` line for `GoUp`), and `normalizeCursors()`.
     - **`moveLines(dir)`**: Move each contiguous line block `[s_k, e_k]` up or down by 1 line (clamping cleanly when the top/bottom-most block hits line `0` or `lineCount() - 1`, or merging adjacent blocks that touch), shifting every cursor/anchor belonging to `[s_k, e_k]` by the block's exact byte delta!
6. **`newLineBelow` (`Ctrl+Enter`) & `newLineAbove` (`Ctrl+Shift+Enter`):**
   - Collect deduplicated target lines (`byteToLineCol(c.cursor).line`) across all cursors.
   - Insert `\n + indent_of_line` below/above each unique line in descending order, placing one empty cursor at the newly created indented position for each unique line!

---

### 5.5 Navigation, Selection, Occurrence Matching & Keyboard Column Box

1. **Multi-Cursor Motion (`src/editor/motion.zig`, `src/actions.zig`, `src/viewport.zig`):**
   - Unify word boundary classification on `CharClass` from `src/editor.zig` (which already handles ASCII word chars, underscores, CJK / non-ASCII UTF-8 letters as `.word`, numbers, punctuation `.non_word`, and whitespace `.space` on codepoint boundaries). Move `actions.zig`'s inline ASCII-only word-jump and word-delete loops into `Editor` multi-cursor methods respecting `by_character_type` (`CharClass` transitions) vs `through_word` (identifier runs + separator skipping) with UTF-8 codepoint awareness.
   - Refactor `moveLeft`, `moveRight`, `moveUp`, `moveDown`, `moveHome` (smart toggle between first non-whitespace byte of line and `line_start`!), `moveEnd`, `moveWordLeft`, `moveWordRight`, `jumpToMatchingBracket`, `moveToEmptyLine` to loop over **all** `cursors`, applying shift vs non-shift semantics independently per cursor (`!shift and !c.isEmpty()` on Left/Right collapses to `c.start()` / `c.end()`; `!shift and !c.isEmpty()` on Up/Down collapses to `start`/`end` before moving row, preserving `desired_col`!), followed by `normalizeCursors()`.
   - **Word Wrap Vertical Motion (`viewport.zig:moveUpVisual`, `moveDownVisual`):** Migrate single `ed.cursor` visual-row stepping to transform **all** cursors using each cursor's own wrap segment & `desired_col` (using `paneRect`/`wrapTextWidth`), then `normalizeCursors()`.
   - **`moveToFileStart` / `moveToFileEnd`:** Without Shift -> collapses to single cursor `(0)` or `(buf.len)`; with Shift -> extends every cursor's `.cursor` to `0` or `buf.len` and calls `normalizeCursors()` (collapsing into `[0, max_anchor]` or `[min_anchor, len]`).
   - **`selectLine` (`Ctrl+L`):** Extends every cursor downward by one full line (sets `anchor` to `line_start` if initially collapsed or partial first line, advances `cursor` to `next_line_start` or `buf.len`; if cursor is already at col 0 of line `L > start_line`, advances to start of `L + 1` or `buf.len`), then `normalizeCursors()`.
   - **`swapSelections`:** Swaps `cursor` and `anchor` on **all** cursors.
   - **`remove_additional_cursors` / `Esc`:** When `isMultiCursor()`, collapses cleanly to `primary()` (`inline_primary[0]`), pushes snapshot to `cursor_history`, reveals `primary()`.

2. **Relative Cursor Spawning (`createCursorRelative`):**
   - Replace broken `self.cursor`-pinned calculation:
   - Snap `dir = -1` (Above) or `+1` (Below):
   - Snapshot existing `cursors`. For **each** existing cursor `c` at `(line_c, sticky_col = max(c.desired_col, byte_col))`:
     - Compute `target_line = line_c + dir` (if `0 <= target_line < buf.lineCount()`, or in visual-row mode when wrap is active if routed through viewport!).
     - Place new cursor at `buf.lineColToByte(target_line, sticky_col)` (clamped to line length & UTF-8 codepoint), preserving `new.desired_col = sticky_col`!
     - Assign next monotonic `seq` to the newly added cursor(s) and set `focus_index` to the frontier-most newly added cursor (`topmost` when going up, `bottommost` when going down) while keeping `primary_index` on the original primary cursor!
   - Append newly created cursors, call `normalizeCursors()`, and cap at `max_cursors` (setting `cursor_limit_hit` if capped).
   - *Result:* Pressing `Ctrl+Alt+↓` N times cleanly places cursors on N consecutive lines even across short/blank lines while remembering the starting column!

3. **Occurrence Matching (`Ctrl+D`, Skip Next, `Ctrl+R`, `Ctrl+Shift+L`):**
   - **Initial Empty-Caret Rule on `Ctrl+D` (`selectWordOrAddCursor`):**
     - Uses `selectWordAt` (`CharClass` codepoint classifier): if any cursor is empty, try expanding empty cursors to the token at caret (`word`/`number` token wins over adjacent whitespace; punctuation tokens if cursor is inside punctuation).
     - Set `word_match_whole = true` iff expansion selected a `.word` or `.number` token; if it selected punctuation (`non_word`) or the user started from a manual non-empty selection, set `word_match_whole = false` (substring matching). If empty caret sits in whitespace with no adjacent token, skip whitespace or no-op without enabling whole-word mode.
   - **Adding Next Occurrence:**
     - Search pattern = text of the `focusCursor()` (or last-added cursor by highest `seq`).
     - Search forward from `last_added.end()`, **wrapping around** `[0 .. last_added.end())`!
     - When `word_match_whole == true`, check candidate left and right neighbors using the **same UTF-8 `CharClass`** (`isWholeTokenWithCharClass`), ensuring both ASCII identifiers AND CJK tokens (`"中文"`) enforce whole-word boundaries consistently instead of ASCII-only `search.isWholeWord`! Skip candidates that overlap existing cursors.
     - Add first valid match `[m_start, m_end)` (same direction/caret side as pattern cursor), set `focus_index` to it, keep `primary_index` unchanged, call `normalizeCursors()`, push to `cursor_history`.
   - **Skip Last Occurrence (`move_selection_to_next_word`):**
     - Locate the cursor with highest `seq` (and its `[start, end)` text); find next valid match after `end` (wrapping around, skipping other cursors). Replace THAT cursor in-place with the new match, preserving all earlier cursors!
   - **Select All Occurrences (`select_all_occurrences`):**
     - Determine search pattern (primary/focus selection, or `selectWordAt` if collapsed — respecting `word_match_whole` if collapsed!).
     - Scan `0 .. buf.len` linearly allocating up to `max_cursors` matches (marking `cursor_limit_hit` if exceeded); preserve `primary_index` on whichever match covered original primary (or `0`); push previous cursor state to `cursor_history`.

4. **Keyboard Column/Box Selection (`Ctrl+Shift+Alt+Up/Down/Left/Right`):**
   - Maintain `col_sel: ?ColumnBoxState = .{ anchor_line, anchor_px, active_line, active_px }` on `Editor`.
   - When first `column_select_*` fires, initialize `col_sel` from `focusCursor()`'s `(line, pixel_x_at_col)`.
   - `column_select_up/down` shifts `active_line` by `-1/+1` (clamped `[0, lineCount() - 1]`).
   - `column_select_left/right` steps `active_px` (or `active_byte_on_active_line`) left/right by one UTF-8 character (`viewport.xForLineCol` / `char_advance` step so empty-region column extension stays predictable!).
   - Rebuilds the multi-cursor list across every line `L` in `[min(anchor_line, active_line) .. max(anchor_line, active_line)]` with:
     - `anchor = linePixelToByte(L, anchor_px)` (clamped to UTF-8 char boundary <= line len),
     - `cursor = linePixelToByte(L, active_px)` (clamped to UTF-8 char boundary <= line len),
     - `focus_index` on `active_line`, `primary_index` on `anchor_line`.
   - Cleared (`col_sel = null`) automatically whenever any non-column command executes.

---

### 5.6 Mouse & Middle-Button Interaction (`src/widgets/mod.zig`, `src/widgets/editors.zig`, `src/viewport.zig`)

1. **Allow Middle Mouse Button (`src/widgets/mod.zig:119`):**
   - Change button gate in widget mouse dispatch so `.mouse_left` AND `.mouse_middle` reach `editors.mouseDown` / `editors.mouseUp` (keeping `.mouse_right` ignored/non-dragging until context menu exists).
   - Add drag mode tracking on `App.WindowChrome` (`drag_mode: enum { none, normal, add_drag, column_box }`, `col_drag_anchor_line: usize`, `col_drag_anchor_x: f32`).
2. **Mouse Press Semantics in `editors.mouseDown`:**
   - Note: Focus clicked pane first cleanly!
   - Snapshot pre-click cursors into `cursor_history` when mutating cursors.
   - Compute `ht = viewport.hitTest(a, x, y)` AND pixel X coordinate in document text space (`doc_x = x - pane.x - gutterW - padLeft + scroll_x`).
   - **Middle-Mouse Button OR `Shift+Alt+LeftClick`:**
     - If `Shift+Alt+Click` and NOT dragging immediately: construct column box from existing `primary()` `(anchor_line, anchor_px)` to `(ht.line, doc_x)`!
     - Initialize `drag_mode = .column_box` anchored at `(ht.line, doc_x)` on `Middle-Mouse Down` (or existing anchor on `Shift+Alt+Click`, starting fresh box at `(ht.line, doc_x)` on `Shift+Alt+Drag`), capture mouse!
   - **`Alt+LeftClick` (`mods.alt and !mods.shift and !mods.ctrl`):**
     - Hit byte offset `off = buf.lineColToByte(ht.line, ht.col)`.
     - **Toggle check:** If `cursorCount() > 1` and `off` lies inside any existing cursor `[c.start(), c.end()]` (inclusive for empty carets on exact offset, or inside `[start, end]` of a selection): **remove** that cursor, `normalizeCursors()`, and finish without starting selection drag.
     - Otherwise: **add** a new cursor `{ cursor = off, anchor = off, desired_col = ht.col, seq = next_seq }`, set `focus_index` to it, set `drag_mode = .add_drag` so holding & dragging `Alt+Click` selects a range for ONLY that newly added cursor!
   - **`Shift+LeftClick` (`mods.shift and !mods.alt`):**
     - Collapse multi-cursor back to primary cursor's anchor (`primary().anchor`), extend `.cursor` to `off`, keep `drag_mode = .normal` anchored at `primary().anchor`.
   - **Plain `LeftClick`:**
     - `setSingle(off, off, ht.col)` (updating `desired_col`, fixing the existing bug where mouse clicks didn't update `desired_col`!), `drag_mode = .normal`.
3. **Mouse Double-Click (`editors.mouseDoubleClick`):**
   - If `ev.mods.alt`: call `selectWordAt(off)` and **add** `[r.start, r.end]` as a new cursor (`focus_index` updated, `normalizeCursors()`) instead of calling `clearExtraCursors()`.
   - Otherwise: existing word selection as single cursor.
4. **Mouse Drag (`editors.mouseMove`):**
   - `.normal`: update single cursor `.cursor = off`, `.desired_col = ht.col`.
   - `.add_drag`: update the newly added cursor (`focus_index`) anchor->dragged range `[drag_anchor_off, off]` and call `normalizeCursors()` (keeping original cursors intact).
   - `.column_box`: compute `col_box` between `(col_drag_anchor_line, col_drag_anchor_x)` and `(ht.line, doc_x)` using `viewport.xToLineByte` across all spanned lines!

---

### 5.7 Keymap Resolution & Conflict Alignment (`src/input/keymap.zig`, `src/commands.zig`, `src/actions.zig`, `src/widgets/editors.zig`)

Because Focus legacy defaults conflict with VS Code on several keybindings, this spec aligns `[editors]` defaults to VS Code parity (user-approved) while keeping non-conflicting Focus chords (`Ctrl+Alt+W/S/X/D`) intact:

| Hotkey | Current focusZ Binding | Approved Design Default (VS Code Parity) | Status / Fallback Notes |
|---|---|---|---|
| `Tab` | `.focus_next_ui_element` (shadows `indent_or_go_to_next_tabstop` — bug `P2-4`) | **`.indent_or_go_to_next_tabstop`** (multi-line selection -> indent lines; else spaces to next tabstop) | Pane navigation uses `Ctrl+1..4`, `Ctrl+Tab`, Command Palette, or `focus-config` override |
| `Shift+Tab` | `Ctrl+Shift+Tab` = `.focus_previous_ui_element` | **`.unindent`** (unindents spanned lines across all cursors) | Matches VS Code & Focus intent |
| `Ctrl+Shift+L` | `.toggle_expand` | **`.select_all_occurrences`** (VS Code default) | `.toggle_expand` stays in Command Palette; `Ctrl+Shift+A` / `Ctrl+Alt+A` can remain alias |
| `Ctrl+Alt+Up/Down` | `.scroll_viewport_up/down` | **`.create_cursor_above` / `.create_cursor_below`** (VS Code Windows default) | Keep `Alt+Shift+Up/Down` and `Ctrl+Shift+Up/Down` aliased so existing tests/muscle memory continue working; viewport scroll stays on `Alt+K/J`, `Alt+E/D`, `Alt+PgUp/PgDn` |
| `Ctrl+Alt+Shift+Arrows` | `.switch_to_left/right/top/bottom_pane` (`keymap.zig:156-159`) | **`.column_select_up/down/left/right`** (NEW commands in `commands.zig`) | **Replaces directional pane-switch default** for VS Code box selection parity; directional `switch_to_*_pane` remains available via Command Palette & custom `focus-config` (pane nav stays on `Ctrl+1..4` / `Ctrl+Tab`) |
| `Ctrl+U` | `.change_case_cycle` (also bound on `Ctrl+Shift+U`) | **`.cursor_undo`** (NEW command, VS Code default) | `.change_case_cycle` already has `Ctrl+Shift+U` (`keymap.zig:288`)! |
| `Ctrl+Shift+K` | Unbound | **`.delete_line`** (VS Code default) | Already exists as `.delete_line` command |
| `Shift+Alt+A` | Unbound | **`.toggle_block_comment`** (VS Code default) | Already exists as `.toggle_block_comment` command |
| `Ctrl+K` / `Ctrl+Y` | `Ctrl+K` = `.cut_to_end_of_line`, `Ctrl+Y` = `.move_selection_to_next_word` | Keep Focus **`Ctrl+Y` = `.move_selection_to_next_word`** (skip match) & `Ctrl+K` = `.cut_to_end_of_line` | Keeps `Ctrl+K` line-cut intact (`Ctrl+K Ctrl+D` remains optional custom chord) |

**Input routing verification:**
- Verify `WM_SYSKEYDOWN` handling (`src/input/input.zig`) and `systemKeyFallback` (`src/widgets/editors.zig`) pass `Ctrl+Alt+Arrows` and `Ctrl+Shift+Alt+Arrows` cleanly through `keymap.mapEventToAction(.editors, ...)` without emitting stray control chars or triggering Windows menu bar focus activation.
- Ensure `[dialog]` and `[palette]` keep `plain(.tab, .focus_next_ui_element)` untouched; only remove the shadowing `plain(.tab, .focus_next_ui_element)` from `editors_defaults`.

---

### 5.8 Rendering, Viewport Reveal, IME & Status Bar (`src/paint/pane.zig`, `src/paint/caret.zig`, `src/paint/chrome.zig`, `src/viewport.zig`)

1. **Dynamic Multi-Cursor Rendering (`src/paint/pane.zig`):**
   - Remove `var all_cursors: [64]CursorPos` completely.
   - Read `const cursors = a.workspace.editor.allCursors();`.
   - **O(visible rows) Viewport Culling:** Since `cursors` is sorted ascending by byte offset, binary-search (`std.sort.lowerBound` / helper) the range of cursors whose `[start(), end()]` overlaps `[vis_first_line_start, vis_last_line_end]`. Both wrapped (`drawWrappedLines`) and unwrapped (`drawPaneBody`) render loops walk only overlapping cursors instead of rescanning `0..64` per row!
   - **Empty-Line Selection Indicator:** When a selection spans across an empty line (`line_len == 0` between `sel.start` and `sel.end`, where selection continues onto a later line), draw a small ~`0.5 * char_advance` selection highlight rectangle at column 0 so empty lines inside `Ctrl+L` / multi-line selections remain clearly visible (VS Code parity).
   - **Cursor Highlight / Caret Distinction:** Render all active carets cleanly; highlight unique active cursor lines subtly without visual clutter.
2. **Scroll Reveal & IME Anchor:**
   - `ensureCursorVisible(a)` follows `editor.focusCursor()` (the cursor most recently added/moved during `Ctrl+D`, `Ctrl+Alt+↑/↓`, `Alt+Click`, or drag; returning to `primary()` when single-cursor or on `Esc`).
   - `paint/caret.zig` (`caretOrigin`, `syncImePos`) anchors the Win32 IME candidate window to `editor.focusCursor()`.
3. **Status Bar (`src/paint/chrome.zig`):**
   - `1` cursor, empty selection: `Ln L, Col C`
   - `1` cursor, non-empty selection: `Ln L, Col C (X selected)` (include lines spanned when multi-line if concise, preserving `i18n` localization keys!)
   - `N > 1` cursors: display `N cursors` (e.g., via `sb_pos_cursors` / `M selected` when total selected bytes > 0).

---

## 6. Testing & Verification Strategy

1. **Core & Undo Unit Tests (`src/editor.zig`, `src/editor/undo.zig`, `src/editor/multicursor.zig`):**
   - **>64 / High-Count Test:** Spawn `200` and `1,000` cursors, run `insertText`, `backspace`, `moveLeft`, `moveDown`, `undo`, `redo` under `std.testing.allocator` (`ReleaseSafe` leak check ensures 0 leaks and 0 overflow panics!). Also test reaching `max_cursors = 10_000` triggers `cursor_limit_hit` safely without OOM/hang.
   - **Exact Selection Merge Rule:** Verify `Ctrl+D` adjacent matches `[0, 2)` and `[2, 4)` in `"abab"` do NOT collapse into `[0, 4)`, whereas `[0, 3)` + `[2, 5)` merge into `[0, 5)`, `[0, 2)` + empty `[2, 2]` merge, and empty `[2, 2]` + `[2, 2]` merge while preserving primary direction.
   - **Multi-Cursor Undo/Redo Round-Trip:** Verify `insertText`, `handleAutoClose`, `acceptCompletion`, `backspace`, `duplicateLinesBelow`, `deleteLine`, `indentLines`, `toggleComment` across 5 cursors undo immediately in **one** `Ctrl+Z` step restoring exact text AND all 5 cursor selections, and `redo` restores both text AND all 5 post-edit cursors! Verify `Ctrl+U` `cursorUndo` restores cursor transitions without modifying buffer text.
   - **Updated Legacy Undo/Keymap Tests:** Replace two-phase assertions in `src/test_main.zig:920-992` with single-press VS Code immediate undo/redo + `Ctrl+U` coverage, and update `src/input/keymap.zig` default tests for the approved VS Code bindings (`Ctrl+Alt+Shift+Arrows` -> `.column_select_*`, `Ctrl+Shift+L` -> `.select_all_occurrences`, `Ctrl+Alt+↑/↓` -> `.create_cursor_*`, `Ctrl+U` -> `.cursor_undo`, `Tab` -> `.indent_or_go_to_next_tabstop`).
   - **Word Classification & CJK Matching:** Verify `CharClass`-based `word_match_whole` on `Ctrl+D` / `Ctrl+Shift+L` for both ASCII identifiers and CJK words (`"中文"`), plus multi-cursor `CharClass` word motions/deletions (`Ctrl+Left/Right`, `Ctrl+Backspace/Delete`).
   - **Cursor Spawning & Column Retention:** Verify `createCursorRelative` repeated `5x` downward across ragged lines (`"abcdef"`, `""`, `"ab"`, `"abcdef"`) spawns 5 cursors AND remembers column 4 on later long lines!
   - **Multi-Line & Line-Op Edge Cases:** Verify `Ctrl+L` repeat extension, `Tab` on multi-line selection preserves col-0 anchor, `Tab` on single-line/empty cursors respects `painter.tab_size` (`1..64`) column stops, `Ctrl+L` + `Tab` / `Shift+Tab` / `Ctrl+/` does NOT affect trailing col-0 line, `Ctrl+J` across 3 selected lines joins all 3 lines cleanly.
   - **Auto-Close & Clipboard:** Verify `handleAutoClose` wraps 3 separate selections with `(...)` and unwraps `(|)` across 3 cursors; verify multi-cursor Copy -> Paste with exact line count (and trailing `\r\n` Excel style) distributes 1-to-1, and whole-line empty-caret copy deduplicates same-line cursors + pastes above line on 1 cursor.
2. **Sibling Pane, Keymap & Integration Tests (`src/test_main.zig`, `src/input/keymap.zig`):**
   - Update existing keymap & sibling-migration tests (`ed.cursor` -> `setSinglePos`/`primary()`, etc.); verify `Tab` / `Shift+Tab`, `Ctrl+Shift+L`, `Ctrl+Alt+↑/↓`, `Ctrl+U`, `Ctrl+Shift+Alt+Arrows` dispatch correctly without `WM_SYSKEYDOWN` or `Tab` focus leakage.
   - Verify sibling-pane `EditNotification` migrates multi-cursors, undo `CursorSnapshot`s, and `cursor_history` safely including post-delete merging when two sibling cursors clamp onto the same byte.
   - Verify mouse events (`Alt+Click` add & toggle-remove, `Alt+Click+Drag`, `Alt+DoubleClick`, `Shift+Alt+Drag`, `Middle-Mouse Drag`) through `widgets/mod.zig` + `editors.zig`.
3. **Pixel & Render Verification (`src/test_render.zig`, `zig build test-render`):**
   - Render `>64` cursors (e.g., 80 cursors across lines) and multi-line selections including blank lines and rectangular box selections; assert pixel boxes exist across all visible cursors and off-screen culling skips non-visible cursors safely.
   - Verify `SyncImePos` follows the active focus cursor.
4. **Automated Gates:**
   - `.\tools\check_layers.ps1` exits `0` with zero Hard-A/B/C violations.
   - `zig build test` (ReleaseSafe) passes 100% of unit/integration tests with zero memory leaks.
   - `zig build test-render` (ReleaseSafe) passes 100% of pixel/D2D/viewport tests.
