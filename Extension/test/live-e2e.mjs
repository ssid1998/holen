// End-to-end against the real Holen app (must be running) and real websites (LIVE_URL, default YouTube):
// video button → quality menu → Holen downloads the file; a browser download is captured by Holen.
import assert from 'node:assert/strict';
import http from 'node:http';
import { existsSync, mkdirSync, mkdtempSync, readFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';

const here = fileURLToPath(new URL('.', import.meta.url));
const extension = fileURLToPath(new URL('..', import.meta.url));
mkdirSync(`${here}artifacts`, { recursive: true });
process.env.PLAYWRIGHT_BROWSERS_PATH ||= `${here}node_modules/.cache/ms-playwright`;
const { chromium } = await import('playwright');
const state = `${homedir()}/Library/Application Support/Holen/downloads.json`;
const downloads = () => JSON.parse(readFileSync(state, 'utf8'));
const statusOf = d => Object.keys(d.status)[0];

async function waitFor(check, message, timeout) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const value = await check();
    if (value) return value;
    await new Promise(resolve => setTimeout(resolve, 500));
  }
  throw new Error(message);
}

const ping = await fetch('http://127.0.0.1:47832/v1/ping', { headers: { 'X-Holen-Client': 'extension' } }).catch(() => null);
assert.ok(ping?.ok, 'Holen app is running');
const before = new Set(downloads().map(d => d.id));

const context = await chromium.launchPersistentContext(mkdtempSync(`${tmpdir()}/holen-live-`), {
  channel: 'chromium', headless: false, viewport: { width: 1280, height: 860 },
  args: [`--disable-extensions-except=${extension}`, `--load-extension=${extension}`],
});
const page = await context.newPage();
const target = process.env.LIVE_URL || 'https://www.youtube.com/watch?v=jNQXAC9IVRw';
await page.goto(target, { waitUntil: 'domcontentloaded' });
const video = page.locator('video').first();
await video.waitFor({ state: 'visible', timeout: 30000 });
// Content scripts load at document_idle, which comes late on ad-heavy pages.
await waitFor(async () => (await page.locator('holen-video-download').count()) > 0, 'extension overlay attaches', 30000);
await video.hover({ force: true });
const at = await video.boundingBox();
await page.mouse.move(at.x + at.width / 2, at.y + at.height / 2, { steps: 5 });
const cdp = await context.newCDPSession(page);
await cdp.send('DOM.enable');
// The overlay's shadow root is closed, so reach it through the DevTools protocol.
// Pages can hold several videos, so run fn in each overlay and return the first non-null result.
async function shadow(fn, ...args) {
  const { nodes } = await cdp.send('DOM.getFlattenedDocument', { depth: -1, pierce: true });
  for (const host of nodes.filter(node => node.nodeName === 'HOLEN-VIDEO-DOWNLOAD')) {
    const { node } = await cdp.send('DOM.describeNode', { nodeId: host.nodeId, depth: 1, pierce: true });
    const { object } = await cdp.send('DOM.resolveNode', { nodeId: node.shadowRoots[0].nodeId });
    const result = await cdp.send('Runtime.callFunctionOn', {
      objectId: object.objectId, returnByValue: true,
      functionDeclaration: `function(...args) { return (${fn.toString()})(this, ...args); }`,
      arguments: args.map(value => ({ value })),
    });
    if (result.result.value) return result.result.value;
  }
  return null;
}
await page.screenshot({ path: `${here}artifacts/live-before-pill.png` });
await waitFor(() => shadow(root => root.querySelector('.pill').classList.contains('visible')), 'pill fades in on hover', 15000);
await page.screenshot({ path: `${here}artifacts/live-youtube-button.png` });
await new Promise(resolve => setTimeout(resolve, 3000));
const clickedAt = Date.now();
await shadow(root => root.querySelector('.pill').classList.contains('visible') && (root.querySelector('.pill').click(), true));
const menu = await waitFor(() => shadow(root => {
  const rows = [...root.querySelectorAll('.row')].map(row => row.textContent);
  return rows.some(text => /^MP4/.test(text)) ? rows : null;
}), 'quality rows appear from the real Holen probe', 60000);
console.log(`menu rows after ${Date.now() - clickedAt} ms:`, menu.join(' | '));
await page.screenshot({ path: `${here}artifacts/live-youtube-menu.png` });
const picked = await shadow(root => {
  const row = [...root.querySelectorAll('.row')].filter(r => /^MP4/.test(r.textContent)).pop();
  if (!row) return null;
  row.click();
  return row.textContent;
});
console.log('picked:', picked);
await waitFor(() => shadow(root => root.querySelector('.menu').hidden || null).then(Boolean), 'menu closes after handoff', 15000);
console.log(`PASS quality sent to Holen from ${target}`);

const added = await waitFor(() => downloads().find(d => !before.has(d.id) && 'media' in d.source), 'Holen lists the media download', 10000);
const done = await waitFor(() => {
  const d = downloads().find(x => x.id === added.id);
  if (statusOf(d) === 'failed') throw new Error(JSON.stringify(d.status));
  return statusOf(d) === 'completed' ? d : null;
}, 'media download completes', 120000);
const file = `${done.directory.replace(/^file:\/\//, '').replace(/\/$/, '')}/${done.fileName}`;
assert.ok(existsSync(decodeURIComponent(file)), `file exists: ${file}`);
console.log(`PASS Holen downloaded ${done.fileName}`);

const server = http.createServer((request, response) => {
  response.writeHead(200, { 'Content-Type': 'text/html' });
  response.end('<a id="file" href="https://github.com/octocat/Hello-World/archive/refs/heads/master.zip">License</a>');
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
await page.goto(`http://127.0.0.1:${server.address().port}/`);
const beforeCapture = new Set(downloads().map(d => d.id));
await page.click('#file');
const captured = await waitFor(() => downloads().find(d => !beforeCapture.has(d.id) && 'direct' in d.source), 'browser download handed to Holen', 15000);
const finished = await waitFor(() => {
  const d = downloads().find(x => x.id === captured.id);
  return statusOf(d) === 'completed' ? d : null;
}, 'captured download completes', 30000);
assert.match(finished.fileName, /\.zip$/, 'captured file keeps the server-provided name');
console.log(`PASS browser download captured: ${finished.fileName}`);

server.close();
await context.close();
console.log('PASS live end-to-end');
