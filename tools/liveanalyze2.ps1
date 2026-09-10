Add-Type -AssemblyName System.Drawing
foreach ($f in 'live_scroll.png','live_hold.png','live_faded.png') {
  $b = New-Object System.Drawing.Bitmap('D:\code\awesome-editor\focusZ\tools\' + $f)
  $runs = @()
  $rs = -1
  for ($y = 4; $y -lt 950; $y += 1) {
    $c = $b.GetPixel(560, $y)
    $isbg = ($c.R -le 26 -and $c.B -le 26 -and $c.G -le 26)
    if (-not $isbg) {
      if ($rs -lt 0) { $rs = $y }
      if ($y -ge 949) { $runs += ,@($rs, $y) }
    } else {
      if ($rs -ge 0) { $runs += ,@($rs, $y - 1); $rs = -1 }
    }
  }
  $out = ""
  foreach ($ru in $runs) {
    $mid = [int](($ru[0] + $ru[1]) / 2)
    $c2 = $b.GetPixel(560, $mid)
    # x extent at mid
    $xs = -1; $xe = -1
    for ($x = 500; $x -lt 580; $x += 1) {
      $c3 = $b.GetPixel($x, $mid)
      $isbg2 = ($c3.R -le 26 -and $c3.B -le 26 -and $c3.G -le 26)
      if (-not $isbg2) { if ($xs -lt 0) { $xs = $x }; $xe = $x }
    }
    $out += "run($($ru[0])..$($ru[1])) rgb=($($c2.R),$($c2.G),$($c2.B)) x=$xs..$xe "
  }
  Write-Host "$f $out"
  $b.Dispose()
}