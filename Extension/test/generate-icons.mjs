import { deflateSync } from 'node:zlib';
import { writeFileSync } from 'node:fs';
const crc = bytes => {
  let value = 0xffffffff;
  for (const byte of bytes) {
    value ^= byte;
    for (let bit = 0; bit < 8; bit++) value = (value >>> 1) ^ ((value & 1) ? 0xedb88320 : 0);
  }
  return (value ^ 0xffffffff) >>> 0;
};
function chunk(type, data) {
  const name = Buffer.from(type);
  const result = Buffer.alloc(data.length + 12);
  result.writeUInt32BE(data.length);
  name.copy(result, 4);
  data.copy(result, 8);
  result.writeUInt32BE(crc(Buffer.concat([name, data])), data.length + 8);
  return result;
}
function insideArrow(x, y) {
  return (x >= .445 && x <= .555 && y >= .22 && y <= .55) ||
    (y >= .44 && y <= .69 && Math.abs(x - .5) <= .25 && Math.abs(x - .5) <= .69 - y && Math.abs(x - .5) >= .55 - y) ||
    (x >= .27 && x <= .73 && y >= .74 && y <= .8);
}
for (const size of [16, 32, 48, 128]) {
  const rows = Buffer.alloc(size * (1 + size * 4));
  for (let y = 0; y < size; y++) for (let x = 0; x < size; x++) {
    const sums = [0, 0, 0, 0];
    for (let sy = 0; sy < 4; sy++) for (let sx = 0; sx < 4; sx++) {
      const px = (x + (sx + .5) / 4) / size;
      const py = (y + (sy + .5) / 4) / size;
      const dx = Math.max(.23 - px, 0, px - .77);
      const dy = Math.max(.23 - py, 0, py - .77);
      if (Math.hypot(dx, dy) > .23) continue;
      const color = insideArrow(px, py) ? [255, 255, 255, 255] : [45, 117, 242, 255];
      color.forEach((value, index) => { sums[index] += value; });
    }
    const offset = y * (1 + size * 4) + 1 + x * 4;
    const alpha = sums[3] / 16;
    rows[offset] = alpha ? sums[0] * 255 / sums[3] : 0;
    rows[offset + 1] = alpha ? sums[1] * 255 / sums[3] : 0;
    rows[offset + 2] = alpha ? sums[2] * 255 / sums[3] : 0;
    rows[offset + 3] = alpha;
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(size, 0);
  header.writeUInt32BE(size, 4);
  header[8] = 8;
  header[9] = 6;
  writeFileSync(new URL(`../icons/${size}.png`, import.meta.url), Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', header), chunk('IDAT', deflateSync(rows)), chunk('IEND', Buffer.alloc(0)),
  ]));
}
console.log('Generated icons at 16, 32, 48, and 128 pixels');
