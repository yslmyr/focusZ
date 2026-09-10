<#
  tools/imgdiff.ps1 —— 逐像素比较 PNG（A6 受控对比原语）
  单对:  .\tools\imgdiff.ps1 -A a.png -B b.png [-X -Y -W -H] [-Ignore x,y,w,h]
  批量:  .\tools\imgdiff.ps1 -PairList pairs.txt      # 每行: name|A|B[|X|Y|W|H]
  容忍区: 差异像素若全部落在 -Ignore 矩形内 -> PASS(ignored=N)；否则 FAIL 并给出区外 bbox。
          （用于 caret：focusZ 光标闪烁 5s 周期，两次运行的相位不可控）
  输出:  name : IDENTICAL | PASS(ignored=N) | FAIL ... | SIZE_DIFF ...
#>
param(
  [string]$A = "", [string]$B = "",
  [int]$X = -1, [int]$Y = -1, [int]$W = -1, [int]$H = -1,
  [string]$Ignore = "",
  [string]$PairList = ""
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
if (-not ('ImgDiff' -as [type])) {
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @"
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class ImgDiff {
  public static string Compare(string pa, string pb, int rx, int ry, int rw, int rh,
                               int ix, int iy, int iw, int ih) {
    using (var ia = new Bitmap(pa)) using (var ib = new Bitmap(pb)) {
      if (ia.Width != ib.Width || ia.Height != ib.Height)
        return "SIZE_DIFF " + ia.Width + "x" + ia.Height + " vs " + ib.Width + "x" + ib.Height;
      int x0 = rx < 0 ? 0 : rx, y0 = ry < 0 ? 0 : ry;
      int x1 = (rw < 0 || x0 + rw > ia.Width) ? ia.Width : x0 + rw;
      int y1 = (rh < 0 || y0 + rh > ia.Height) ? ia.Height : y0 + rh;
      var ra = new Rectangle(0, 0, ia.Width, ia.Height);
      var da = ia.LockBits(ra, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
      var db = ib.LockBits(ra, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
      int stride = Math.Abs(da.Stride);
      int n = stride * ia.Height;
      var ba = new byte[n]; var bb = new byte[n];
      Marshal.Copy(da.Scan0, ba, 0, n); Marshal.Copy(db.Scan0, bb, 0, n);
      ia.UnlockBits(da); ib.UnlockBits(db);
      long diff = 0, outside = 0;
      int mnx = int.MaxValue, mxx = -1, mny = int.MaxValue, mxy = -1;
      int onx = int.MaxValue, oxx = -1, ony = int.MaxValue, oxy = -1;
      for (int y = y0; y < y1; y++) {
        int row = y * stride;
        for (int x = x0; x < x1; x++) {
          int i = row + x * 4;
          if (ba[i] != bb[i] || ba[i+1] != bb[i+1] || ba[i+2] != bb[i+2]) {
            diff++;
            if (x < mnx) mnx = x; if (x > mxx) mxx = x;
            if (y < mny) mny = y; if (y > mxy) mxy = y;
            bool inIgn = iw > 0 && x >= ix && x < ix + iw && y >= iy && y < iy + ih;
            if (!inIgn) {
              outside++;
              if (x < onx) onx = x; if (x > oxx) oxx = x;
              if (y < ony) ony = y; if (y > oxy) oxy = y;
            }
          }
        }
      }
      string roi = "roi=(" + x0 + "," + y0 + ")-(" + (x1-1) + "," + (y1-1) + ")";
      if (diff == 0) return "IDENTICAL " + roi;
      if (outside == 0) return "PASS(ignored=" + diff + ") bbox=(" + mnx + "," + mny + ")-(" + mxx + "," + mxy + ") " + roi;
      return "FAIL diff=" + diff + " outside=" + outside + " outbbox=(" + onx + "," + ony + ")-(" + oxx + "," + oxy + ") " + roi;
    }
  }
}
"@
}
function Parse-Ignore([string]$s) {
  if ($s -eq "") { return @(-1,-1,-1,-1) }
  $p = $s.Split(',')
  return @([int]$p[0], [int]$p[1], [int]$p[2], [int]$p[3])
}
$ig = Parse-Ignore $Ignore
if ($PairList -ne "") {
  foreach ($line in (Get-Content -LiteralPath $PairList)) {
    if ($line.Trim() -eq "" -or $line.StartsWith('#')) { continue }
    $f = $line.Split('|')
    $name = $f[0]
    $rx = if ($f.Count -gt 3) { [int]$f[3] } else { -1 }
    $ry = if ($f.Count -gt 4) { [int]$f[4] } else { -1 }
    $rw = if ($f.Count -gt 5) { [int]$f[5] } else { -1 }
    $rh = if ($f.Count -gt 6) { [int]$f[6] } else { -1 }
    $in = if ($f.Count -gt 7) { Parse-Ignore $f[7] } else { $ig }
    Write-Output ("$name : " + [ImgDiff]::Compare($f[1], $f[2], $rx, $ry, $rw, $rh, $in[0], $in[1], $in[2], $in[3]))
  }
} else {
  Write-Output ([ImgDiff]::Compare($A, $B, $X, $Y, $W, $H, $ig[0], $ig[1], $ig[2], $ig[3]))
}
