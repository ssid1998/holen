import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

// Requires librsvg's rsvg-convert. Source is the bare Needle Down Burst mark in this tree.
// 16 px and 32 px apply a subtle stroke weight bump in the 384 viewBox so the needle stem stays crisp at toolbar sizes.
const sourcePath = fileURLToPath(new URL('../icons/holen-arrow-amber.svg', import.meta.url));
const baseSvg = readFileSync(sourcePath, 'utf8');

function svgWithStroke(width) {
  return baseSvg.replace(
    'fill="url(#holenAmber)"/>',
    `fill="url(#holenAmber)" stroke="url(#holenAmber)" stroke-width="${width}" stroke-linejoin="round" stroke-linecap="round"/>`,
  );
}

for (const size of [16, 32, 48, 128]) {
  const output = fileURLToPath(new URL(`../icons/${size}.png`, import.meta.url));
  const svgInput = size <= 16 ? svgWithStroke(6) : size <= 32 ? svgWithStroke(3) : baseSvg;
  const result = spawnSync('rsvg-convert', ['--width', String(size), '--height', String(size), '--output', output], {
    input: svgInput,
    stdio: ['pipe', 'inherit', 'inherit'],
  });
  if (result.error || result.status !== 0) {
    throw new Error('Icon rendering failed. Install librsvg and run this command again.', { cause: result.error });
  }
}
console.log('Generated bare Holen amber arrow icons at 16, 32, 48, and 128 pixels');
