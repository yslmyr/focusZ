Add-Type -AssemblyName System.Drawing
foreach ($f in 'live_scroll.png','live_hold.png','live_faded.png') {
  $b = New-Object System.Drawing.Bitmap('D:\code\awesome-editor\focusZ\tools\' + $f)
  $runs = @(); $rs = -1
  for ($y = 6; $y -lt 950; $y += 1) {
    $c = $b.GetPixel(560, $y)   # strip x=430 -> screen 2730 (track zone maybe)
    $isbg = ($c.R -le 26 -and $c.B -le 26 -and $c.G -le 26)
    if (-not $isbg -and $rs -lt 0) { $rs = $y }
    if ($isbg -and $rs -ge 0) { $runs += $rs.ToString() + '..' + ($y-1); $rs = -1 }
  }
  if ($rs -ge 0) { $runs += $rs.ToString() + '..949' }
  # thumb x extent at first run mid
  $out = ""
  if ($runs.Count -gt 0) {
    $p = $runs[0].Split('..'); $mid = ([int]$p[0] + [int]$p[1]) / 2
    $xs = -1; $xe = -1
    for ($x = 500; $x -lt 580; $x += 1) {
      $c3 = $b.GetPixel($x, $mid)
      $isbg2 = ($c3.R -le 26 -and $c3.B -le 26 -and $c3.G -le 26)
      if (-not $isbg2) { if ($xs -lt 0) { $xs = $x }; $xe = $x }
    }
    $c2 = $b.GetPixel(560, $mid)
    $out = "mid=$mid thumb=($($c2.R),$($c2.G),$($c2.B)) xext=$xs..$xe"
  }
  Write-Host "$f runs=$($runs -join ';') $out"
  $b.Dispose()
}