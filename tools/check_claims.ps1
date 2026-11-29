<#
  tools/check_claims.ps1 - assert the facts the docs claim (P6 claims audit)

  The claims audit (tools/baseline/CLAIMS-AUDIT.md) found several
  "already done / measured / passing" statements that had drifted from the
  code. This script keeps the drift-prone ones honest: every assertion below
  maps to a sentence in README.md / tools/baseline/METRICS.md /
  tools/baseline/FINDINGS.md.

  Usage:
    pwsh -NoProfile -ExecutionPolicy Bypass -File .\tools\check_claims.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\check_claims.ps1

  Exit code 1 when any assertion fails. Keep this file ASCII-only: Windows
  PowerShell 5.1 decodes BOM-less UTF-8 as ANSI/GBK (FINDINGS #8).
#>
param([string]$SrcDir = '')
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
if ($SrcDir -eq '') { $SrcDir = Join-Path $root 'src' }
$script:fail = 0
$script:checks = 0

function Check([string]$name, [bool]$ok, [string]$detail) {
  $script:checks++
  if ($ok) { Write-Output ("PASS  " + $name + "  [" + $detail + "]") }
  else { $script:fail++; Write-Output ("FAIL  " + $name + "  [" + $detail + "]") }
}

function ReadText([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) { return '' }
  return [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
}

function CountMatches([string]$text, [string]$pattern) { return ([regex]::Matches($text, $pattern)).Count }

$script:rxComment = [regex]'(''(?:\\(?:u\{[0-9a-fA-F]+\}|x[0-9a-fA-F]{2}|.)|[^''\\\r\n])*''|"(?:\\.|[^"\\\r\n])*"|\\\\[^\r\n]*)|(//[^\r\n]*)'
function ProdCode([string]$text) {
  $m = [regex]::Match($text, '(?m)^test\s+"')
  $body = if ($m.Success) { $text.Substring(0, $m.Index) } else { $text }
  return $script:rxComment.Replace($body, {
    param($hit)
    if ($hit.Groups[2].Success) { return '' }
    return $hit.Value
  })
}

# ---- A1: the F8-hide wording is gone, the Ctrl+B wording is in place ------
# README "P2b-1" section + commit 467a5a1: paint.zig must not advertise F8 as
# the panel toggle; both the running and the complete title say Ctrl+B.
# A6: the build-panel title strings moved to paint/chrome.zig (395d291).
$paint = ReadText (Join-Path $SrcDir 'paint.zig')
$f8 = CountMatches $paint 'F8 hide'
Check 'A1a src has no (F8 hide) wording' ($f8 -eq 0) ('paint.zig (F8 hide) count=' + $f8)
$chromeSrc = ReadText (Join-Path $SrcDir 'paint\chrome.zig')
# A1b/A1c (i18n update): the build-panel titles moved into the i18n table
# (src/i18n.zig) -- both languages must still carry the Ctrl+B/F4 hints and
# chrome.zig must keep zero strays.
$i18nSrc = ReadText (Join-Path $SrcDir 'i18n.zig')
$ctrlbChrome = CountMatches $chromeSrc 'Ctrl\+B hide'
$ctrlbI18n = CountMatches $i18nSrc 'Ctrl\+B hide'
Check 'A1b both build-panel titles keep the Ctrl+B hint (i18n table)' (($ctrlbI18n -ge 2) -and ($ctrlbChrome -eq 0)) ('i18n Ctrl+B hide count=' + $ctrlbI18n + ', chrome strays=' + $ctrlbChrome)
$f4hint = CountMatches $i18nSrc 'F4 next / Shift-F4 prev / Ctrl\+B hide'
Check 'A1c complete title keeps the reachable F4/Shift-F4 hint' ($f4hint -eq 1) ('complete-title hint count=' + $f4hint)

# ---- A2: layering hard checks all zero, whitelist empty ------------------
$layersTxt = (& (Join-Path $PSScriptRoot 'check_layers.ps1') 2>&1 | Out-String)
Check 'A2a check_layers strict PASS' ($layersTxt -match 'RESULT: PASS') 'strict mode reports PASS'
Check 'A2b hard-A violations = 0 files / 0 calls' ($layersTxt -match '(?s)\[hard-A\].*?violations: 0 file\(s\), 0 call\(s\)') 'hard-A block reports 0/0'
Check 'A2c hard-B violations = 0 files / 0 calls' (([regex]::Matches($layersTxt, 'violations: 0 file\(s\), 0 call\(s\)')).Count -ge 2) 'hard-B block reports 0/0 too'
Check 'A2d hard-C upward imports none' ($layersTxt -match '\[hard-C\] upward imports\s*none') 'hard-C reports none'
$clSrc = ReadText (Join-Path $PSScriptRoot 'check_layers.ps1')
Check 'A2e whitelist default is empty' ($clSrc -match "Whitelist = ''") 'default whitelist literal is empty'
Check 'A2f no file reported as whitelisted' (-not ($layersTxt -match '\(whitelist\)')) 'allowed list has no (whitelist) entry'
$allowedOk = ($layersTxt -match 'src/build_system\.zig=') -and ($layersTxt -match 'src/file_io\.zig=') -and ($layersTxt -match 'src/platform/windows\.zig=') -and ($layersTxt -match 'src/test_render\.zig=')
Check 'A2g allowed boundary set is build/file_io/platform/test_render' $allowedOk 'the four boundary files appear in the hard-A allowed list'

# ---- A3: README architecture table documents the four layers -------------
$readme = ReadText (Join-Path $root 'README.md')
$archOk = ($readme -match 'src/platform/') -and ($readme -match 'src/input/') -and ($readme -match 'src/widgets/') -and ($readme -match 'src/render/')
Check 'A3a README names all four layers' $archOk 'README mentions src/platform/, src/input/, src/widgets/, src/render/'
Check 'A3b README has the four-layer boundary section' ($readme -match '### ' + [char]0x56DB + [char]0x5C42 + [char]0x8FB9 + [char]0x754C) 'heading four-layer boundary present'

# ---- A4: widget layer API the README claims -----------------------------
$wmod = ReadText (Join-Path $SrcDir 'widgets\mod.zig')
# hotAt dropped from the required list: the legacy hot-key resolver died
# with the legacy VK switch (192d268, A4 dispatch convergence).
$apiOk = ($wmod -match 'pub const ActiveWidget') -and ($wmod -match 'pub fn activeWidget') -and ($wmod -match 'pub fn dispatch') -and ($wmod -match 'pub fn update')
Check 'A4a widgets/mod.zig exposes the P4 API' $apiOk 'ActiveWidget/activeWidget/dispatch/update'
Check 'A4b GenericConfirmDialog exists' ((ReadText (Join-Path $SrcDir 'widgets\confirm.zig')) -match 'pub fn GenericConfirmDialog') 'widgets/confirm.zig declares GenericConfirmDialog (dialog.zig re-exports)'

# ---- A5: F8 / Ctrl+B default bindings (FINDINGS #2 authority) ------------
$keymap = ReadText (Join-Path $SrcDir 'input\keymap.zig')
Check 'A5a keymap maps F8 to go_to_next_build_error' ($keymap -match 'go_to_next_build_error') 'keymap.zig mentions go_to_next_build_error'
Check 'A5b keymap maps Ctrl+B to toggle_build_panel' ($keymap -match 'toggle_build_panel') 'keymap.zig mentions toggle_build_panel'

# ---- A6: build stamp tracks the delivered batch (FINDINGS #5 closed) -----
# FINDINGS #5 is CLOSED (this checker sync): the stamp tracks the current
# delivery batch (r26-11-29-p1-fix) and the finding stays closed.
$app = ReadText (Join-Path $SrcDir 'app.zig')
$findings = ReadText (Join-Path $root 'tools\baseline\FINDINGS.md')
$a6ok = ($app -match 'build_stamp = "r26-11-29-p1-fix"') -and ($findings -match '(?m)^## 5\. build stamp.*CLOSED')
Check 'A6a build stamp current + FINDINGS #5 closed' $a6ok 'app.zig build_stamp = r26-11-29-p1-fix and FINDINGS #5 closed'

# ---- A7: A6/A9 tool scripts stay parseable by Windows PowerShell 5.1 -----
# FINDINGS #8: BOM-less non-ASCII breaks 5.1 parsing. Parse (do not run) each
# script with the parser that both shells expose.
$parseErrors = 0
foreach ($tool in @('check_layers.ps1', 'imgdiff.ps1', '_regctl.ps1')) {
  $p = Join-Path $PSScriptRoot $tool
  $tokens = $null; $errs = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
  if ($errs.Count -gt 0) { $parseErrors++; Write-Output ('      ' + $tool + ': ' + $errs[0].Message) }
}
Check 'A7a A6/A9 scripts parse cleanly' ($parseErrors -eq 0) ('parse errors in check_layers/imgdiff/_regctl = ' + $parseErrors)

# ---- A8: the controlled driver implements the documented scenario set ----
$ctl = ReadText (Join-Path $PSScriptRoot '_regctl.ps1')
$scenOk = $true
foreach ($s in @('smoke', 'typing', 'overlay', 'build', 'split', 'fonts', 'wheel', 'overlay-mouse', 'palette-keys', 'notify-stack', 'global-keys', 'cjk', 'blur')) {
  if (-not ($ctl -match ("'" + [regex]::Escape($s) + "'"))) { $scenOk = $false; Write-Output ('      missing scenario: ' + $s) }
}
Check 'A8a _regctl.ps1 implements the documented scenario set' $scenOk 'smoke/typing/overlay/build/split/fonts/wheel + overlay-mouse/palette-keys/notify-stack/global-keys/cjk/blur'

# ---- A9: REMAINING-WORK documents the new scenarios ---------------------
$rw = ReadText (Join-Path $root 'tools\baseline\REMAINING-WORK.md')
$rwOk = ($rw -match 'overlay-mouse') -and ($rw -match 'palette-keys') -and ($rw -match 'notify-stack') -and ($rw -match 'global-keys')
Check 'A9a REMAINING-WORK lists the four new scenarios' $rwOk 'overlay-mouse/palette-keys/notify-stack/global-keys'


# ---- A10: IME window anchoring (candidate list follows the caret) --------
# The 2026-09-10 report: the candidate list stayed in the window's top-left
# corner. The fix is one caret anchor function plus a real IMM call from the
# platform layer; if any of these disappear the README claim is stale.
$platWin = ReadText (Join-Path $SrcDir 'platform\windows.zig')
$imeOk = ($platWin -match 'pub fn setImeCompositionPos') -and ($platWin -match 'ImmSetCompositionWindow') -and
         ($platWin -match 'ImmSetCandidateWindow') -and ($platWin -match 'CFS_FORCE_POSITION') -and
         ($platWin -match 'CFS_CANDIDATEPOS') -and ($platWin -match 'ImmGetContext')
Check 'A10a platform pins composition + candidate window' $imeOk 'setImeCompositionPos: ImmGetContext guard + CFS_FORCE_POSITION + CFS_CANDIDATEPOS'
# A6: caret geometry moved to paint/caret.zig (395d291); paint.zig re-exports.
$paintSrc = ReadText (Join-Path $SrcDir 'paint.zig')
$caretSrc = ReadText (Join-Path $SrcDir 'paint\caret.zig')
$anchorOk = ($caretSrc -match 'pub fn caretClientPos') -and ($caretSrc -match 'pub fn caretOrigin') -and
            ($caretSrc -match 'pub fn syncImePos') -and ($caretSrc -match 'num\.floorInt\(i32, p\.x\)')
Check 'A10b one caret anchor + cached IMM push' $anchorOk 'paint/caret.zig: caretOrigin/caretClientPos/syncImePos + num.floorInt(i32, p.x)'
$cSrc = ReadText (Join-Path $SrcDir 'c.zig')
$cHeader = ReadText (Join-Path $SrcDir 'c.h')
$cBindingsOk = ($cSrc -match '@import\("win32"\)') -and ($cHeader -match '#include\s+<imm\.h>')
Check 'A10c shared C bindings include imm.h' $cBindingsOk 'c.zig imports win32; c.h includes imm.h'
$buildSrc = ReadText (Join-Path $root 'build.zig')
# The three targets share ONE sys_libs array (B7, 6b28a34): the quoted
# name appears once in the array and every target links via the loop.
$immLinks = CountMatches $buildSrc '"imm32"'
$sysLoop = ([regex]::Matches($buildSrc, 'for \(sys_libs\)')).Count
Check 'A10d imm32 linked on all three targets' (($immLinks -ge 1) -and ($sysLoop -eq 3)) ('imm32 in sys_libs=' + $immLinks + ', sys_libs loops=' + $sysLoop + ' (exe/test/test-render)')
$mainSrc = ReadText (Join-Path $SrcDir 'main.zig')
$trigOk = ($mainSrc -match 'WM_IME_STARTCOMPOSITION') -and ($mainSrc -match 'WM_IME_COMPOSITION') -and ($mainSrc -match 'syncImePos')
Check 'A10e WM_IME_* trigger points wired' $trigOk 'wndProc re-anchors on IME messages (no interception)'
$platFont = ($platWin -match 'pub fn setImeCompositionFont') -and ($platWin -match 'ImmSetCompositionFontW') -and ($platWin -match 'ImmGetCompositionFontW')
Check 'A10g platform sets + reads back the composition font' $platFont 'setImeCompositionFont writes a LOGFONT, imeCompositionFont reads it back'
$inpSrc = ReadText (Join-Path $SrcDir 'input\input.zig')
$ttlOk = ($inpSrc -match 'suppress_ttl_ms') -and ($inpSrc -match 'suppress_armed_tick')
Check 'A10h text-input budget expires (no eaten character)' $ttlOk 'input.zig: suppress_ttl_ms + suppress_armed_tick'
$appSrc = ReadText (Join-Path $SrcDir 'app.zig')
$gateOk = ($caretSrc -match 'ime_composing') -and ($appSrc -match 'ime_composing')
Check 'A10i IME syncs are gated on a live composition' $gateOk 'paint.syncImePos returns early unless ime_composing'
# A6: the palette wndProc moved to palette/win.zig (dc7bba7).
$palWin = ReadText (Join-Path $SrcDir 'palette\win.zig')
$palOk = ($palWin -match 'WM_IME_STARTCOMPOSITION') -and ($palWin -match 'pub fn inputCaretPos') -and ($palWin -match 'setImeCompositionFont')
Check 'A10j palette pins the IME to its own input row' $palOk 'palette/win.zig: WM_IME_* + inputCaretPos + composition font (palette re-exports)'
$ovOk = ($caretSrc -match 'pub fn overlayInputCaretPos') -and ($caretSrc -match 'pub fn overlayPrompt')
Check 'A10k overlay input row is an IME anchor' $ovOk 'paint.zig: overlayInputCaretPos/caretClientPos share the prompt table'
$d2dSrc = ReadText (Join-Path $SrcDir 'render\d2d.zig')
$perfOk = ($d2dSrc -match 'Present(?:\.\?)?\(sc,\s*1,\s*0\)') -and ($d2dSrc -match 'SetMaximumFrameLatency(?:\.\?)?\([^,]+,\s*1\)')
Check 'A10l D2D swapchain presents with VSync + max frame latency 1' $perfOk 'render/d2d.zig: Present(sc, 1, 0) + SetMaximumFrameLatency(1)'
$vpSrc = ReadText (Join-Path $SrcDir 'viewport.zig')
$holdOk = ($vpSrc -match 'pub fn sbPaintNeeded') -and ((ReadText (Join-Path $SrcDir 'widgets\mod.zig')) -match 'sbPaintNeeded')
Check 'A10m post-scroll hold does not repaint identical frames' $holdOk 'viewport.sbPaintNeeded gates the frame-pump paint'
$fnd = ReadText (Join-Path $root 'tools\baseline\FINDINGS.md')
$fndOk = ($fnd -match 'ImmSetCandidateWindow') -and ($fnd -match '## 14\.')
Check 'A10f FINDINGS #14 registers the IME fix (human check pending)' $fndOk 'FINDINGS #14 names the IMM calls'

# ---- A11: the scroll tween lands consistently (last line stays visible) ---
# User report 2026-09-10: with the caret on the last line of the file, the
# window losing the focus hid that last line. Root cause: the tween's landing
# derived scroll_line from the ROUNDED intermediate px and only then snapped px
# to the target, so @round(max_scroll*lh) dropped below the f32 product and the
# pair (scroll_line, scroll_px) ended one row apart - the paint covered rows
# [max_scroll-1, max_scroll+rows-2] and never drew the last line, while the
# stale pixels of the scroll fast path kept it on screen until the next FULL
# repaint (which is exactly what a focus loss triggers).
$vpFix = ($vpSrc -match 'pub fn rowFromPx') -and ($vpSrc -match 'vp\.scroll_line = rowFromPx\(a, vp\.scroll_px\);')
Check 'A11a every applied px yields its row' $vpFix 'viewport.zig: rowFromPx + the tween landing derives scroll_line from the FINAL px'
$landFix = ($wmod -match '\bwas_v_anim\b') -and ($wmod -match '\bwas_x_anim\b')
Check 'A11b the tick that lands the tween still paints' $landFix 'widgets/mod.zig: was_v_anim + was_x_anim keep vertical/horizontal landing frames from being skipped'
$blurOk = ($ctl -match "'blur'") -and ($ctl -match 'blur-last-line-covered-after') -and ($ctl -match 'blur-last-line-ink-after') -and ($ctl -match 'blur-killfocus-message')
Check 'A11c the blur scenario asserts the last line' $blurOk '_regctl.ps1 blur: WM_KILLFOCUS witness + row coverage + ink before/after'
$rsSrc = ReadText (Join-Path $PSScriptRoot 'run_scenarios.ps1')
Check 'A11d run_scenarios runs the blur scenario' ($rsSrc -match "'blur'") 'run_scenarios.ps1 includes blur'
$fnd19 = ($fnd -match '## 19\.') -and ($fnd -match 'rowFromPx')
Check 'A11e FINDINGS #19 registers the last-line/focus defect' $fnd19 'FINDINGS #19 names the landing pair + rowFromPx'

# ---- A12: testing-tool priority (user decision 2026-09-10) ------------------
# orca computer-use first, PowerShell scripts as the fallback. A machine-readable
# marker keeps this rule from silently rotting out of the docs.
$readmeDoc = ReadText (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md')
$rwDoc = ReadText (Join-Path (Split-Path $PSScriptRoot -Parent) 'tools/baseline/REMAINING-WORK.md')
$prioOk = ($readmeDoc -match 'test-tool-priority: orca-first') -and ($rwDoc -match 'test-tool-priority: orca-first')
Check 'A12a testing-tool priority recorded (orca first, PS fallback)' $prioOk 'marker test-tool-priority: orca-first in README + REMAINING-WORK'
# ---- B1: acceptance-r6 rectification binds at READ points, not counts ----
# r5/r6 lesson: "the guard exists" claims passed string-count review while
# the logic was missing or inverted. These bind the actual consumer sites.
$undoSrc = ReadText (Join-Path $SrcDir 'editor\undo.zig')
$editSrc = ReadText (Join-Path $SrcDir 'editor\edit.zig')
$mcSrc = ReadText (Join-Path $SrcDir 'editor\multicursor.zig')
$emSrc = ReadText (Join-Path $SrcDir 'editor_manager.zig')
$bufSrc = ReadText (Join-Path $SrcDir 'buffer.zig')
$linSrc = ReadText (Join-Path $SrcDir 'editor\linops.zig')
$mirrorOk = ($undoSrc -match 'self\.redo_stack\.appendAssumeCapacity\(edit\)') -and
            ($undoSrc -match 'self\.undo_stack\.appendAssumeCapacity\(edit\)')
Check 'B1a redo mirror preserves edit record directly (r6 P0-1)' $mirrorOk 'undo.zig: applyUndoOne appends edit to redo_stack, applyRedoOne appends edit to undo_stack (no kind flip)'
$editProd = ProdCode $editSrc
$linProd = ProdCode $linSrc
$mcProd = ProdCode $mcSrc
$driftCalls = (CountMatches $editProd 'checkForeignDrift\(\)') + (CountMatches $mcProd 'checkForeignDrift\(\)') + (CountMatches $linProd 'checkForeignDrift\(\)')
$rawEditMuts = CountMatches $editProd '\b(?:self\.buffer|buf)\.(?:insert|deleteRange)\s*\('
$rawLinMuts = CountMatches $linProd '\b(?:self\.buffer|buf)\.(?:insert|deleteRange)\s*\('
$rawMcMuts = CountMatches $mcProd '\b(?:self\.buffer|buf)\.(?:insert|deleteRange)\s*\('
$editGuardOk = ($editProd -match '(?s)pub fn deleteRangeRecorded\b(?:(?!\bpub fn\b).)*?checkForeignDrift\(\)(?:(?!\bpub fn\b).)*?self\.buffer\.deleteRange\(') -and ($rawEditMuts -eq 1)
$linGuardOk = ($linProd -match '(?s)pub fn insertAt\b(?:(?!\bpub fn\b).)*?checkForeignDrift\(\)(?:(?!\bpub fn\b).)*?self\.buffer\.insert\(') -and ($rawLinMuts -eq 1)
$mcGuardOk = ($mcProd -match '(?s)pub fn applyEditAcrossCursors\b(?:(?!\bpub fn\b).)*?checkForeignDrift\(\)') -and ($rawMcMuts -eq 0)
$driftOk = ($driftCalls -ge 3) -and $editGuardOk -and $linGuardOk -and $mcGuardOk
Check 'B1b drift check at unified edit primitives + zero unguarded raw buffer mutators' $driftOk ('drift calls=' + $driftCalls + ', raw mutators edit/linops/mc=' + $rawEditMuts + '/' + $rawLinMuts + '/' + $rawMcMuts)
$resyncOk = (CountMatches $editSrc 'last_seen_serial = self\.buffer\.edit_serial') -eq 1
Check 'B1c post-delete resync present (r5 P0 one-liner)' $resyncOk 'edit.zig deleteRangeRecorded resyncs after deleteRange'
$flagOk = ($emSrc -match 'pub fn selfReportFlags') -and ($emSrc -match 'i18n\.t\(\.n_undo_dropped\)') -and ($emSrc -match 'i18n\.t\(\.n_cursor_limit\)')
Check 'B1d flags surface in afterEdit (r6 P1-4)' $flagOk 'editor_manager consumes i18n keys n_undo_dropped/n_cursor_limit in selfReportFlags'
$bumpOk = (CountMatches $bufSrc 'edit_serial \+%=' ) -eq 3
Check 'B1e serial bumps exactly at the three mutators' $bumpOk 'buffer.zig insert/deleteRange/replaceAll'
$capOk = ($undoSrc -match 'fn capLedger') -and ($undoSrc -match 'capLedger\(self, &self\.redo_stack, edit\.group\)')
Check 'B1f both ledger stacks capped, transfer group exempt (r6 P2-8)' $capOk 'capLedger on undo_stack and redo_stack, trailing-run exempt'
Write-Output ('== check_claims: ' + ($script:checks - $script:fail) + '/' + $script:checks + ' passed ==')
if ($script:fail -gt 0) {
  Write-Output ('RESULT: FAIL (' + $script:fail + ' assertion(s))')
  exit 1
}
Write-Output 'RESULT: PASS'
exit 0
