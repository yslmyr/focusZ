Add-Type -AssemblyName System.Drawing
$b = New-Object System.Drawing.Bitmap('D:\code\awesome-editor\focusZ\tools\full_maxed.png')
Write-Host "size $($b.Width)x$($b.Height)"
# scan for scrollbar thumb: at several y, sample x=2820..2879
foreach ($y in 200,300,400,500,600,700,800) {
  $run = ""
  $prev = 0
  for ($x = 2500; $x -lt 2880; $x += 2) {
    $c = $b.GetPixel($x, $y)
    $isbg = ($c.R -le 24 -and $c.B -le 24 -and $c.G -le 24)
    $k = if ($isbg) { 0 } else { 1 }
    if ($k -ne $prev) { $run += "[$x=$($c.R),$($c.G),$($c.B)]"; $prev = $k }
  }
  Write-Host "y=$y $run"
}
# find thumb: pixels along x=2865 (just left of edge) from y=100 to 1600
$sb = New-Object System.Text.StringBuilder
$state = 0
for ($y = 90; $y -lt 1600; $y += 1) {
  $c = $b.GetPixel(2865, $y)
  $isbg = ($c.R -le 24)
  if (-not $isbg -and $state -eq 0) { $state = 1; [void]$sb.Append("start=$y ") }
  if ($isbg -and $state -eq 1) { $state = 0; [void]$sb.Append("end=$y ") }
}
Write-Host $sb.ToString()
$b.Dispose()