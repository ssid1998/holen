import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

// Requires librsvg's rsvg-convert. Source is the approved vector bundled in this tree.
// 16 px and 32 px apply a +14 white stroke weight bump in the 512 viewBox so the needle stem stays crisp at toolbar sizes.
const sourcePath = fileURLToPath(new URL('../icons/holen-logo-amber.svg', import.meta.url));
const baseSvg = readFileSync(sourcePath, 'utf8');
const smallSvg = baseSvg.replace(
  'fill="#FFFFFF"/>',
  'fill="#FFFFFF" stroke="#FFFFFF" stroke-width="14" stroke-linejoin="round" stroke-linecap="round"/>',
);

for (const size of [16, 32, 48, 128]) {
  const output = fileURLToPath(new URL(`../icons/${size}.png`, import.meta.url));
  const svgInput = size <= 32 ? smallSvg : baseSvg;
  const result = spawnSync('rsvg-convert', ['--width', String(size), '--height', String(size), '--output', output], {
    input: svgInput,
    stdio: ['pipe', 'inherit', 'inherit'],
  });
  if (result.error || result.status !== 0) {
    throw new Error('Icon rendering failed. Install librsvg and run this command again.', { cause: result.error });
  }
}
console.log('Generated Holen amber icons at 16, 32, 48, and 128 pixels');
