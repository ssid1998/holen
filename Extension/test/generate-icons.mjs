import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

// Requires librsvg's rsvg-convert. Source is the approved vector bundled in this tree.
const source = fileURLToPath(new URL('../icons/holen-logo-amber.svg', import.meta.url));
for (const size of [16, 32, 48, 128]) {
  const output = fileURLToPath(new URL(`../icons/${size}.png`, import.meta.url));
  const result = spawnSync('rsvg-convert', ['--width', String(size), '--height', String(size), '--output', output, source], { stdio: 'inherit' });
  if (result.error || result.status !== 0) {
    throw new Error('Icon rendering failed. Install librsvg and run this command again.', { cause: result.error });
  }
}
console.log('Generated Holen amber icons at 16, 32, 48, and 128 pixels');
