<#
  tools/check_layers.ps1 - layering hard checks + metrics (plan A7/A8)

  Hard check A (window/system API): a Win32 *call* - "w.<fn>(" - may only appear in
    src/c.zig, src/platform/**.zig, and the explicit whitelist.
    Constant and type references (w.WM_PAINT, w.RECT, w.WPARAM, w.HWND ...) are exempt:
    they are data/layout, not behavior, and focus's own platform files use them directly.
  Hard check B (graphics API): a "gdip.<fn>(" call may only appear in src/c.zig,
    src/platform/**.zig, src/render*.zig and the whitelist. The GDI+/D2D/DWrite bindings
    ARE the renderer backend's implementation detail (plan s4.4 keeps them there).
  Hard check C: files under src/{platform,input,widgets,render,paint,palette,editor} and
    top-level src/{render,buffer}.zig must not import upward; pure leaf files
    src/small_buf.zig and src/num.zig may only import "std".
  Hard check D: raw `extern "<dll>"` declarations are only allowed in $isCore
    (enforced on src/test_render.zig too).
  Hard check E: gdip.<fn>() calls outside $isCore must match the strict graphics
    prefix whitelist (Gdip*/Gdiplus*/D2D1*/DWrite*/D3D11*/DXGI*/CreateDXGI* or
    explicit offscreen-bitmap GDI calls); enforced on src/test_render.zig too.
  Hard check F: COM `lpVtbl` references are only allowed in src/render*,
    src/platform/*, src/c.zig, and src/test_render.zig.
  Hard check G: file-level @import graph must be a strict DAG (0 SCC cycles).

  Whitelist: EMPTY from the end of P4 on - palette.zig and notify.zig now call the
             platform layer like everything else, so nothing may hide behind it.
  Test scaffold (P5): src/test_render.zig builds its own offscreen DCs and reads the
             pixels back, so it is exempt in hard-A, hard-B, and hard-F, while
             hard-D and hard-E are enforced on it.
  Metrics:   per-file physical and non-empty line counts, key module totals, and
             whitelist hits.

  Usage:
    .\tools\check_layers.ps1              # strict: exit 1 when a hard check fails
    .\tools\check_layers.ps1 -Baseline    # baseline mode: report only, exit 0

  Keep this file ASCII-only (see tools/baseline/FINDINGS.md #8).
#>
param(
  [switch]$Baseline,
  [string]$Whitelist = '',
  [string]$SrcDir = ''
)
$ErrorActionPreference = 'Continue'
if ($SrcDir -eq '') { $SrcDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'src' }
$srcRoot = Split-Path $SrcDir -Parent
$wl = @()
if ($Whitelist -ne '') { $wl = $Whitelist.Split(',') | ForEach-Object { $_.Trim() } }

# Strip // comments only outside char literals, double-quoted strings, and Zig \\ multiline strings.
$rxComment = [regex]'(''(?:\\(?:u\{[0-9a-fA-F]+\}|x[0-9a-fA-F]{2}|.)|[^''\\\r\n])*''|"(?:\\.|[^"\\\r\n])*"|\\\\[^\r\n]*)|(//[^\r\n]*)'
function Get-CodeText([string]$path) {
  $raw = [System.IO.File]::ReadAllText($path)
  return $rxComment.Replace($raw, {
    param($m)
    if ($m.Groups[2].Success) { return '' }
    return $m.Value
  })
}

$rxCall = [regex]'\b(w|gdip)\.([A-Za-z_][A-Za-z0-9_]*)\s*\('
$rxExtern = [regex]'\bextern\s+"[^"]+"'
# Graphics-prefix whitelist for hard-E: any gdip.<fn>() outside $isCore MUST
# match a graphics/D2D/DWrite/D3D11/DXGI prefix or an explicit bitmap/DC GDI call.
$rxGdipGraphics = [regex]'^(?:Gdip|Gdiplus|D2D1|DWrite|D3D11|DXGI|CreateDXGI|CreateCompatibleDC$|CreateCompatibleBitmap$|DeleteDC$|SelectObject$|DeleteObject$|BitBlt$|SetDIBitsToDevice$|GetDIBits$|CreateDIBSection$)'
$rxLpVtbl = [regex]'\blpVtbl\b'
$files = Get-ChildItem -Path $SrcDir -Recurse -File -Filter '*.zig' | Sort-Object FullName
$codeByRel = @{}
$allowedHits = @{}
$violA = @{}
$violB = @{}
$violD = @{}
$violE = @{}
$violENames = @{}
$violF = @{}
foreach ($f in $files) {
  $rel = ($f.FullName.Substring($srcRoot.Length + 1)) -replace '\\', '/'
  $code = Get-CodeText $f.FullName
  $codeByRel[$rel] = $code
  $nw = 0
  $ng = 0
  $ne = 0
  $badGdip = @()
  foreach ($m in $rxCall.Matches($code)) {
    if ($m.Groups[1].Value -eq 'w') {
      $nw++
    } else {
      $ng++
      $fnName = $m.Groups[2].Value
      if (-not $rxGdipGraphics.IsMatch($fnName)) {
        $ne++
        if ($badGdip -notcontains $fnName) { $badGdip += $fnName }
      }
    }
  }
  # Core boundaries: raw declarations (c.zig), the platform layer, the file-system
  # boundary (file_io.zig - plan 4.1 keeps it) and the process/pipe boundary
  # (build_system.zig, focus build_system_windows.jai's counterpart; renamed 8a84a8b).
  # P5/P1-18: src/test_render.zig is exempt only in hard-A, hard-B, and hard-F
  # (offscreen DCs + pixel readback); hard-D and hard-E are enforced on it too.
  $isCore = ($rel -eq 'src/c.zig') -or ($rel -like 'src/platform/*') -or
            ($rel -eq 'src/file_io.zig') -or ($rel -eq 'src/build_system.zig')
  $isRenderTest = ($rel -eq 'src/test_render.zig')
  $isWhitelisted = $wl -contains $f.Name
  $isRenderBackend = ($rel -like 'src/render*')
  $isComAllowed = $isRenderBackend -or ($rel -like 'src/platform/*') -or
                  ($rel -eq 'src/c.zig') -or $isRenderTest
  if (($nw + $ng) -gt 0) {
    if ($isCore -or $isRenderTest) {
      $allowedHits[$rel] = "w=$nw gdip=$ng"
    } elseif ($isWhitelisted) {
      $allowedHits[($rel + ' (whitelist)')] = "w=$nw gdip=$ng"
    } else {
      if ($nw -gt 0) { $violA[$rel] = $nw }
      if ($ng -gt 0 -and -not $isRenderBackend) { $violB[$rel] = $ng }
    }
  }
  if (-not $isCore) {
    $nd = $rxExtern.Matches($code).Count
    if ($nd -gt 0) { $violD[$rel] = $nd }
    if ($ne -gt 0) {
      $violE[$rel] = $ne
      $violENames[$rel] = ($badGdip -join ',')
    }
  }
  if (-not $isComAllowed) {
    $nf = $rxLpVtbl.Matches($code).Count
    if ($nf -gt 0) { $violF[$rel] = $nf }
  }
}

Write-Output '== check_layers =='
Write-Output '[hard-A] Win32 call sites (w.<fn>)'
Write-Output ('  allowed: ' + (($allowedHits.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '))
$aTotal = ($violA.Values | Measure-Object -Sum).Sum
if ($null -eq $aTotal) { $aTotal = 0 }
Write-Output ('  violations: ' + $violA.Count + ' file(s), ' + $aTotal + ' call(s)')
foreach ($k in ($violA.GetEnumerator() | Sort-Object Value -Descending)) { Write-Output ('    ' + $k.Key + '=' + $k.Value) }

Write-Output '[hard-B] graphics calls (gdip.<fn>) outside c.zig/platform/render*'
$bTotal = ($violB.Values | Measure-Object -Sum).Sum
if ($null -eq $bTotal) { $bTotal = 0 }
Write-Output ('  violations: ' + $violB.Count + ' file(s), ' + $bTotal + ' call(s)')
foreach ($k in ($violB.GetEnumerator() | Sort-Object Value -Descending)) { Write-Output ('    ' + $k.Key + '=' + $k.Value) }

$upRules = @{}
$upRules['platform']   = @('app.zig','paint.zig','paint/','draw.zig','widgets/','input/','render.zig','render/','overlay.zig','palette.zig','palette/','notify.zig','keymap.zig','editor_manager.zig')
$upRules['input']      = @('app.zig','paint.zig','paint/','draw.zig','widgets/','overlay.zig','palette.zig','palette/','notify.zig')
$upRules['render']     = @('app.zig','paint.zig','paint/','draw.zig','widgets/','overlay.zig','palette.zig','palette/','notify.zig')
$upRules['widgets']    = @('main.zig','config.zig','theme_manager.zig','file_io.zig','search.zig')
$upRules['paint']      = @('widgets/','main.zig','actions.zig')
$upRules['palette']    = @('app.zig','search.zig','paint.zig','paint/','widgets/','overlay.zig','editor_manager.zig','actions.zig','main.zig','deferred.zig','build_run.zig','history.zig','theme_manager.zig','config.zig')
$upRules['editor']     = @('app.zig','paint.zig','paint/','draw.zig','widgets/','input/','render.zig','render/','overlay.zig','palette.zig','palette/','notify.zig','keymap.zig','editor_manager.zig','actions.zig','platform/','c.zig','main.zig')
$upRules['render.zig'] = @('app.zig','paint.zig','paint/','draw.zig','widgets/','overlay.zig','palette.zig','palette/','notify.zig','actions.zig','editor_manager.zig','main.zig','input/','editor.zig','editor/','buffer.zig')
$upRules['buffer.zig'] = @('app.zig','paint.zig','paint/','draw.zig','widgets/','input/','render.zig','render/','overlay.zig','palette.zig','palette/','notify.zig','editor.zig','editor/','editor_manager.zig','actions.zig','platform/','c.zig','main.zig')

$upViolations = @()
foreach ($ruleTarget in ($upRules.Keys | Sort-Object)) {
  $d = Join-Path $SrcDir $ruleTarget
  if (-not (Test-Path -LiteralPath $d)) { continue }
  $ruleFiles = if (Test-Path -LiteralPath $d -PathType Leaf) {
    @(Get-Item -LiteralPath $d)
  } else {
    Get-ChildItem -Path $d -Recurse -File -Filter '*.zig' | Sort-Object FullName
  }
  foreach ($f in $ruleFiles) {
    $rel = ($f.FullName.Substring($srcRoot.Length + 1)) -replace '\\', '/'
    $t = Get-CodeText $f.FullName
    foreach ($m in [regex]::Matches($t, '@import\(\s*"([^"]+)"\s*\)')) {
      $imp = $m.Groups[1].Value
      foreach ($bad in $upRules[$ruleTarget]) {
        $isBad = if ($bad.EndsWith('/')) {
          ($imp -like "$bad*") -or ($imp -like "*/$bad*")
        } else {
          ($imp -eq $bad) -or ($imp -like "*/$bad")
        }
        if ($isBad) { $upViolations += ("$rel -> $imp (rule: $ruleTarget)") }
      }
    }
  }
}
$leafFiles = @('src/small_buf.zig', 'src/num.zig')
$leafViolations = @()
foreach ($lfRel in $leafFiles) {
  $lfPath = Join-Path $srcRoot ($lfRel -replace '/', '\')
  if (-not (Test-Path -LiteralPath $lfPath -PathType Leaf)) { continue }
  $t = Get-CodeText $lfPath
  foreach ($m in [regex]::Matches($t, '@import\(\s*"([^"]+)"\s*\)')) {
    $imp = $m.Groups[1].Value
    if ($imp -ne 'std') {
      $leafViolations += ("$lfRel -> $imp (rule: pure-leaf)")
    }
  }
}
Write-Output '[hard-C] upward imports'
if ($upViolations.Count -eq 0) { Write-Output '  none' } else { $upViolations | ForEach-Object { Write-Output ('  ' + $_) } }
Write-Output '[hard-C-leaf] pure-leaf imports (small_buf.zig, num.zig)'
if ($leafViolations.Count -eq 0) { Write-Output '  none' } else { $leafViolations | ForEach-Object { Write-Output ('  ' + $_) } }

Write-Output '[hard-D] raw extern "<dll>" outside core'
$dTotal = ($violD.Values | Measure-Object -Sum).Sum
if ($null -eq $dTotal) { $dTotal = 0 }
Write-Output ('  violations: ' + $violD.Count + ' file(s), ' + $dTotal + ' decl(s)')
foreach ($k in ($violD.GetEnumerator() | Sort-Object Value -Descending)) { Write-Output ('    ' + $k.Key + '=' + $k.Value) }

Write-Output '[hard-E] non-graphics gdip.<fn>() outside core (graphics whitelist)'
$eTotal = ($violE.Values | Measure-Object -Sum).Sum
if ($null -eq $eTotal) { $eTotal = 0 }
Write-Output ('  violations: ' + $violE.Count + ' file(s), ' + $eTotal + ' call(s)')
foreach ($k in ($violE.GetEnumerator() | Sort-Object Value -Descending)) { Write-Output ('    ' + $k.Key + '=' + $k.Value + ' [' + $violENames[$k.Key] + ']') }

Write-Output '[hard-F] COM lpVtbl outside render*/platform/*/c.zig/test_render.zig'
$fTotal = ($violF.Values | Measure-Object -Sum).Sum
if ($null -eq $fTotal) { $fTotal = 0 }
Write-Output ('  violations: ' + $violF.Count + ' file(s), ' + $fTotal + ' ref(s)')
foreach ($k in ($violF.GetEnumerator() | Sort-Object Value -Descending)) { Write-Output ('    ' + $k.Key + '=' + $k.Value) }

Write-Output '[metrics] line counts (physical/non-empty; no thresholds)'
$physLines = @{}
$nonEmptyLines = @{}
foreach ($f in $files) {
  $rawLines = [System.IO.File]::ReadAllLines($f.FullName)
  $phys = $rawLines.Count
  $nonEmpty = 0
  foreach ($ln in $rawLines) {
    if ($ln.Trim().Length -gt 0) { $nonEmpty++ }
  }
  $rel = ($f.FullName.Substring($srcRoot.Length + 1)) -replace '\\', '/'
  $physLines[$rel] = $phys
  $nonEmptyLines[$rel] = $nonEmpty
}
$top = $physLines.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 8
Write-Output ('  top: ' + (($top | ForEach-Object { "$($_.Key)=$($_.Value)/$($nonEmptyLines[$_.Key])" }) -join ', '))
$mainPhys = if ($physLines.ContainsKey('src/main.zig')) { $physLines['src/main.zig'] } else { 0 }
$mainNe = if ($nonEmptyLines.ContainsKey('src/main.zig')) { $nonEmptyLines['src/main.zig'] } else { 0 }
$renderPhys = if ($physLines.ContainsKey('src/render.zig')) { $physLines['src/render.zig'] } else { 0 }
$renderNe = if ($nonEmptyLines.ContainsKey('src/render.zig')) { $nonEmptyLines['src/render.zig'] } else { 0 }
$bufPhys = if ($physLines.ContainsKey('src/buffer.zig')) { $physLines['src/buffer.zig'] } else { 0 }
$bufNe = if ($nonEmptyLines.ContainsKey('src/buffer.zig')) { $nonEmptyLines['src/buffer.zig'] } else { 0 }
$palPhys = ($physLines.GetEnumerator() | Where-Object { $_.Key -like 'src/palette/*' } | Measure-Object -Property Value -Sum).Sum
if ($null -eq $palPhys) { $palPhys = 0 }
$palNe = ($nonEmptyLines.GetEnumerator() | Where-Object { $_.Key -like 'src/palette/*' } | Measure-Object -Property Value -Sum).Sum
if ($null -eq $palNe) { $palNe = 0 }
$edPhys = ($physLines.GetEnumerator() | Where-Object { $_.Key -like 'src/editor/*' } | Measure-Object -Property Value -Sum).Sum
if ($null -eq $edPhys) { $edPhys = 0 }
$edNe = ($nonEmptyLines.GetEnumerator() | Where-Object { $_.Key -like 'src/editor/*' } | Measure-Object -Property Value -Sum).Sum
if ($null -eq $edNe) { $edNe = 0 }
$totalPhys = ($physLines.Values | Measure-Object -Sum).Sum
if ($null -eq $totalPhys) { $totalPhys = 0 }
$totalNe = ($nonEmptyLines.Values | Measure-Object -Sum).Sum
if ($null -eq $totalNe) { $totalNe = 0 }
Write-Output ("  key: main.zig=$mainPhys/$mainNe  render.zig=$renderPhys/$renderNe  buffer.zig=$bufPhys/$bufNe  palette/=$palPhys/$palNe  editor/=$edPhys/$edNe")
Write-Output ("  totals: files=$($files.Count)  physical=$totalPhys  non_empty=$totalNe")

# Hard check G: file-level @import SCC computation (Tarjan, iterative; strict DAG).
$relByFullLower = @{}
$sccNodes = New-Object 'System.Collections.Generic.List[string]'
foreach ($f in $files) {
  $rel = ($f.FullName.Substring($srcRoot.Length + 1)) -replace '\\', '/'
  $fullNorm = [System.IO.Path]::GetFullPath($f.FullName).ToLowerInvariant()
  $relByFullLower[$fullNorm] = $rel
  $sccNodes.Add($rel)
}
$sccNodes.Sort()
$sccAdj = @{}
foreach ($f in $files) {
  $rel = ($f.FullName.Substring($srcRoot.Length + 1)) -replace '\\', '/'
  $adjList = New-Object 'System.Collections.Generic.List[string]'
  $seenNb = New-Object 'System.Collections.Generic.HashSet[string]'
  $code = $codeByRel[$rel]
  foreach ($m in [regex]::Matches($code, '@import\(\s*"([^"]+)"\s*\)')) {
    $imp = $m.Groups[1].Value
    if (-not $imp.EndsWith('.zig')) { continue }
    $resolved = [System.IO.Path]::GetFullPath((Join-Path $f.DirectoryName $imp)).ToLowerInvariant()
    if ($relByFullLower.ContainsKey($resolved)) {
      $dst = $relByFullLower[$resolved]
      if ($seenNb.Add($dst)) { $adjList.Add($dst) }
    }
  }
  $adjList.Sort()
  $sccAdj[$rel] = $adjList
}
$tarjanIdx = 0
$indexMap = @{}
$lowlink = @{}
$onStack = New-Object 'System.Collections.Generic.HashSet[string]'
$tStack = New-Object 'System.Collections.Generic.Stack[string]'
$callStack = New-Object 'System.Collections.Generic.Stack[object]'
$sccList = New-Object 'System.Collections.Generic.List[object]'
foreach ($start in $sccNodes) {
  if ($indexMap.ContainsKey($start)) { continue }
  $indexMap[$start] = $tarjanIdx
  $lowlink[$start] = $tarjanIdx
  $tarjanIdx++
  $tStack.Push($start)
  [void]$onStack.Add($start)
  $callStack.Push(@{ v = $start; i = 0; nb = $sccAdj[$start] })
  while ($callStack.Count -gt 0) {
    $frame = $callStack.Peek()
    $v = $frame.v
    $nb = $frame.nb
    if ($frame.i -lt $nb.Count) {
      $wNode = $nb[$frame.i]
      $frame.i++
      if (-not $indexMap.ContainsKey($wNode)) {
        $indexMap[$wNode] = $tarjanIdx
        $lowlink[$wNode] = $tarjanIdx
        $tarjanIdx++
        $tStack.Push($wNode)
        [void]$onStack.Add($wNode)
        $callStack.Push(@{ v = $wNode; i = 0; nb = $sccAdj[$wNode] })
      } elseif ($onStack.Contains($wNode)) {
        if ($indexMap[$wNode] -lt $lowlink[$v]) { $lowlink[$v] = $indexMap[$wNode] }
      }
    } else {
      [void]$callStack.Pop()
      if ($lowlink[$v] -eq $indexMap[$v]) {
        $comp = New-Object 'System.Collections.Generic.List[string]'
        while ($true) {
          $x = $tStack.Pop()
          [void]$onStack.Remove($x)
          $comp.Add($x)
          if ($x -eq $v) { break }
        }
        $isSelfLoop = ($comp.Count -eq 1) -and ($sccAdj[$v].Contains($v))
        if ($comp.Count -gt 1 -or $isSelfLoop) {
          $comp.Sort()
          $sccList.Add([PSCustomObject]@{ Count = $comp.Count; First = $comp[0]; Members = ($comp -join ', ') })
        }
      }
      if ($callStack.Count -gt 0) {
        $parent = $callStack.Peek().v
        if ($lowlink[$v] -lt $lowlink[$parent]) { $lowlink[$parent] = $lowlink[$v] }
      }
    }
  }
}
Write-Output '[hard-G] file-level @import SCCs (strict DAG)'
Write-Output ('  violations: ' + $sccList.Count + ' cycle(s)')
if ($sccList.Count -gt 0) {
  $sccSorted = @($sccList | Sort-Object @{ Expression = { $_.Count }; Descending = $true }, @{ Expression = { $_.First }; Ascending = $true })
  $sccNum = 0
  foreach ($entry in $sccSorted) {
    $sccNum++
    Write-Output ('    scc#' + $sccNum + ' (' + $entry.Count + ' files): ' + $entry.Members)
  }
}

$hardFail = ($violA.Count -gt 0) -or ($violB.Count -gt 0) -or ($upViolations.Count -gt 0) -or ($leafViolations.Count -gt 0) -or ($violD.Count -gt 0) -or ($violE.Count -gt 0) -or ($violF.Count -gt 0) -or ($sccList.Count -gt 0)
if ($hardFail -and -not $Baseline) { Write-Output 'RESULT: FAIL (see above)'; exit 1 }
if ($hardFail) { Write-Output 'RESULT: baseline recorded (violations expected until P4)' } else { Write-Output 'RESULT: PASS' }
exit 0
