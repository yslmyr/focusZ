Add-Type -AssemblyName System.Drawing
$b = New-Object System.Drawing.Bitmap('D:\code\awesome-editor\focusZ\tools\full_maxed.png')
foreach ($y in 730, 750, 770) {
  $sb = New-Object System.Text.StringBuilder
  for ($x = 2780; $x -lt 2880; $x += 1) {
    $c = $b.GetPixel($x, $y)
    $isbg = ($c.R -le 24 -and $c.B -le 24 -and $c.G -le 24)
    if (-not $isbg) { [void]$sb.AppendFormat("x{0}=({1},{2},{3}) ", $x, $c.R, $c.G, $c.B) }
  }
  Write-Host "y=$y  $($sb.ToString())"
}
$b.Dispose()