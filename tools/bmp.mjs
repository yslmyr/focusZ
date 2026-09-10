
import fs from "node:fs";
export function readBmp(path) {
  const buf = fs.readFileSync(path);
  const dataOff = buf.readUInt32LE(10);
  const w = buf.readInt32LE(18);
  const h = buf.readInt32LE(22);
  const bpp = buf.readUInt16LE(28);
  const bytes = bpp / 8;
  const topDown = h < 0;
  const H = Math.abs(h);
  const stride = Math.ceil((w * bytes) / 4) * 4;
  function px(x, y) {
    const row = topDown ? y : H - 1 - y;
    const off = dataOff + row * stride + x * bytes;
    return { b: buf[off], g: buf[off + 1], r: buf[off + 2] };
  }
  return { w, H, px };
}
