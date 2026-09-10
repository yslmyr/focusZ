Add-Type -AssemblyName System.Drawing
foreach ($f in 'wheel_t35.png','wheel_t135.png','wheel_done.png') {
  $b = New-Object System.Drawing.Bitmap('D:\code\awesome-editor\focusZ\tools\' + $f)
  # find first bright text pixel rows in text area x=200..600, y=100..690
  $firstY = -1
  $runs = @()
  $runStart = -1
  for ($y = 120; $y -lt 700; $y += 1) {
    $bright = $false
    for ($x = 250; $x -lt 600; $x += 4) {
      $c = $b.GetPixel($x, $y)
      if ($c.R -gt 120) { $bright = $true; break }
    }
    if ($bright -and $runStart -lt 0) { $runStart = $y }
    if (-not $bright -and $runStart -ge 0) { $runs += $runStart; $runStart = -1 }
  }
  if ($runStart -ge 0) { $runs += $runStart }
  $b.Dispose()
  Write-Host "$f first-lines: $($runs -join ',')"
}