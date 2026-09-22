// Mixed-line ink scanner: reads a raw BGRA frame (FOCUSZ_FRAME_DUMP dump or
// a converted screenshot) plus its .size and measures the vertical ink band
// of the leading "gg" glyphs on three consecutive editor rows
// (gggg / gg<ZH>gg / gggg). Usage: node tools/_mixline_scan.mjs <frame.raw>
// Prints per-row ink bands + PASS/FAIL (rows 2/3 must agree within 1px).
import { readFileSync } from 'node:fs';

const rawPath = process.argv[2];
if (!rawPath) { console.error('usage: node _mixline_scan.mjs <frame.raw>'); process.exit(2); }
const sizeTxt = readFileSync(rawPath + '.size', 'utf8').trim();
const [W, H] = sizeTxt.split('x').map(Number);
const buf = readFileSync(rawPath);
if (buf.length < W * H * 4) { console.error(`frame truncated: ${buf.length} < ${W * H * 4}`); process.exit(2); }

// luminance of the BGRA pixel (byte order B,G,R,A little-endian)
const lum = (x, y) => {
  const o = (y * W + x) * 4;
  return (buf[o] + 2 * buf[o + 1] + buf[o + 2]) / 4; // G weighted
};
// modal color on a coarse grid (for the report + a floor to reject noise)
const counts = new Map();
for (let y = 0; y < H; y += 7) {
  for (let x = 0; x < W; x += 7) {
    const c = buf.readUInt32LE((y * W + x) * 4) & 0xFFFFFF;
    counts.set(c, (counts.get(c) ?? 0) + 1);
  }
}
let bg = 0, bgN = 0;
for (const [c, n] of counts) if (n > bgN) { bg = c; bgN = n; }
const bgL = ((bg & 0xFF) + 2 * ((bg >> 8) & 0xFF) + ((bg >> 16) & 0xFF)) / 4;
// text ink = clearly brighter than the background; shadows, the current-line
// highlight, the gutter divider and the selection are all dim -> excluded
const inkAt = (x, y) => lum(x, y) > bgL + 60;

const xL = Math.floor(W * 0.02);
const xR = Math.floor(W * 0.985); // keep the scrollbar AND window shadow out
const yT = Math.floor(H * 0.04); // skip the title bar band when hunting rows
const yB = Math.floor(H * 0.96);
// y-profile of bright ink columns in the content area
const prof = new Int32Array(H);
for (let y = yT; y < yB; y++) {
  let c = 0;
  for (let x = xL; x < xR; x++) if (inkAt(x, y)) c++;
  prof[y] = c;
}
// bands = runs of prof>0 (within the scanned range)
const bands = [];
{
  let y = yT;
  while (y < yB) {
    if (prof[y] > 0) {
      const y0 = y;
      while (y < yB && prof[y] > 0) y++;
      let sum = 0;
      for (let i = y0; i < y; i++) sum += prof[i];
      bands.push([y0, y - 1, sum]);
    } else y++;
  }
}
console.log(`frame ${W}x${H} bg=#${bg.toString(16).padStart(6, '0')} bands: ${bands.map(b => `y${b[0]}-${b[1]} n${b[2]}`).join(' ')}`);

// blank-frame guard: the D2D readback dump can come up essentially black
// (locked desktop / flip-model present) - say so instead of "measuring" noise
if (bgN > (W / 7) * (H / 7) * 0.95) {
  console.log('FAIL frame is blank (D2D readback black) - capture a screenshot and convert it instead');
  process.exit(1);
}

// rows 2..4 = the first three bands tall enough to be text (title/status bar
// text is excluded by the yT/yB crop; the shadow by the luminance floor)
const textBands = bands.filter(b => b[1] - b[0] + 1 >= 8);
if (textBands.length < 4) { console.log(`FAIL need 4 text rows, found ${textBands.length}`); process.exit(1); }
const grid0 = textBands[1][0] - textBands[0][0];
console.log(`text rows: ${textBands.slice(0, 4).map(b => `y${b[0]}-${b[1]}`).join(' ')}  grid=${grid0}px`);

// row 2's ink clusters on its mid scan (3 y probes); the FIRST cluster is the
// line number (a different digit on every row - must not enter the window)
const r2band = textBands[1];
const midY = Math.floor((r2band[0] + r2band[1]) / 2);
const rowInk = (x) => inkAt(x, midY) || inkAt(x, midY - 3) || inkAt(x, midY + 3);
const clusters = [];
{
  let s = -1, last = -1;
  for (let x = xL; x <= xR; x++) {
    if (rowInk(x)) { if (s < 0) s = x; last = x; }
    else if (s >= 0 && x - last > 8) { clusters.push([s, last]); s = -1; }
  }
  if (s >= 0) clusters.push([s, last]);
}
if (clusters.length < 2) { console.log(`FAIL row2 clusters: ${JSON.stringify(clusters)}`); process.exit(1); }
const x0 = clusters[1][0], x1 = clusters[clusters.length - 1][1];
const winR = Math.floor(x0 + (x1 - x0 + 1) * 0.40); // leading "gg" of a 4-glyph cluster
console.log(`row2 clusters ${JSON.stringify(clusters)} -> text x${x0}-${x1}, leading-gg window x${x0}-${winR}`);

// ink y-band of a text band inside the window
const rowBand = (b) => {
  let y0 = -1, y1 = -1;
  for (let y = b[0]; y <= b[1]; y++) {
    for (let x = x0; x <= winR; x++) if (inkAt(x, y)) { if (y0 < 0) y0 = y; y1 = y; break; }
  }
  return [y0, y1];
};
const r2 = rowBand(textBands[1]), r3 = rowBand(textBands[2]), r4 = rowBand(textBands[3]);
console.log(`row2 (gggg)   ink y${r2[0]}-${r2[1]}`);
console.log(`row3 (ggZHgg) ink y${r3[0]}-${r3[1]}`);
console.log(`row4 (gggg)   ink y${r4[0]}-${r4[1]}`);
// within-cell offset: ink top relative to the row's grid slot (the slot tops
// come from row1's ink top + k * grid pitch - same glyphs every row, so the
// ink-to-cell offset is comparable across rows)
const top1 = textBands[0][0];
const off = (r, k) => r[0] - (top1 + k * grid0);
const o2 = off(r2, 1), o3 = off(r3, 2), o4 = off(r4, 3);
console.log(`within-cell ink offsets: row2 ${o2}px, row3 ${o3}px, row4 ${o4}px`);
const d = o3 - o2;
console.log(`mixed-row offset vs latin: ${d}px`);
const pass = Math.abs(d) <= 1 && o2 >= 0 && o3 >= 0;
console.log(pass ? 'PASS mixed row matches latin rows (line grid pinned)' : 'FAIL mixed row is offset from latin rows');
process.exit(pass ? 0 : 1);
