Add-Type -AssemblyName System.Drawing
foreach ($f in 'sb_near.png','sb_scroll.png','sb_hold.png','sb_faded.png') {
  $b = New-Object System.Drawing.Bitmap('D:\code\awesome-editor\focusZ\tools\' + $f)
  $runs = @(); $rs = -1
  for ($y = 10; $y -lt 900; $y += 1) {
    $c = $b.GetPixel(565, $y)   # screen x = 2300+565 = 2865
    $isbg = ($c.R -le 26 -and $c.B -le 26 -and $c.G -le 26)
    if (-not $isbg -and $rs -lt 0) { $rs = $y }
    if ($isbg -and $rs -ge 0) { $runs += $rs.ToString() + '..' + ($y-1); $rs = -1 }
  }
  if ($rs -ge 0) { $runs += $rs.ToString() + '..899' }
  # sample the color mid of first run; also scan thumb x extent at that y
  $out = ""
  if ($runs.Count -gt 0) {
    $parts = $runs[0].Split('..')
    $mid = ([int]$parts[0] + [int]$parts[1]) / 2
    $c2 = $b.GetPixel(565, $mid)
    $xs = -1; $xe = -1
    for ($x = 500; $x -lt 580; $x += 1) {
      $c3 = $b.GetPixel($x, $mid)
      $isbg2 = ($c3.R -le 26 -and $c3.B -le 26 -and $c3.G -le 26)
      if (-not $isbg2) { if ($xs -lt 0) { $xs = $x }; $xe = $x }
    }
    $out = "mid=$mid color=($($c2.R),$($c2.G),$($c2.B)) xext=$xs..$xe"
  }
  Write-Host "$f runs=$($runs -join ';') $out"
  $b.Dispose()
}