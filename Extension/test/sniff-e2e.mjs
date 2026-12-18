// Against the running Holen app: a page yt-dlp can't read, whose player loads an HLS stream through hls.js.
// The extension must sniff the playlist, offer its qualities, and Holen must download the pick.
import assert from 'node:assert/strict';
import http from 'node:http';
import { mkdtempSync, readFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';

const here = fileURLToPath(new URL('.', import.meta.url));
const extension = fileURLToPath(new URL('..', import.meta.url));
process.env.PLAYWRIGHT_BROWSERS_PATH ||= `${here}node_modules/.cache/ms-playwright`;
const { chromium } = await import('playwright');
const state = `${homedir()}/Library/Application Support/Holen/downloads.json`;
const downloads = () => JSON.parse(readFileSync(state, 'utf8'));

async function waitFor(check, message, timeout) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const value = await check();
    if (value) return value;
    await new Promise(resolve => setTimeout(resolve, 300));
  }
  throw new Error(message);
}

// The playlist address is assembled at runtime so it never appears in the HTML yt-dlp reads.
const page = `<!doctype html><title>Sniff test</title><body style="margin:0;background:#111">
<video id="v" muted autoplay style="width:960px;height:540px;display:block"></video>
<script src="https://cdn.jsdelivr.net/npm/hls.js@1"></script>
<script>
  const src = ['https://test-streams.mux.dev', 'x36xhzz', 'x36xhzz' + '.m3u' + '8'].join('/');
  const hls = new Hls(); hls.loadSource(src); hls.attachMedia(document.getElementById('v'));
</script>`;
const server = http.createServer((request, response) => response.writeHead(200, { 'Content-Type': 'text/html' }).end(page));
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));

const context = await chromium.launchPersistentContext(mkdtempSync(`${tmpdir()}/holen-sniff-`), {
  channel: 'chromium', headless: false, viewport: { width: 1200, height: 800 },
  args: [`--disable-extensions-except=${extension}`, `--load-extension=${extension}`],
});
const tab = await context.newPage();
await tab.goto(`http://127.0.0.1:${server.address().port}/`);
await waitFor(() => tab.evaluate(() => document.getElementById('v').readyState >= 2), 'hls.js starts playback', 30000);
assert.match(await tab.evaluate(() => document.getElementById('v').currentSrc), /^blob:/, 'player uses a blob, so there is no file URL to read');
await waitFor(async () => (await tab.locator('holen-video-download').count()) > 0, 'overlay attaches', 15000);

const cdp = await context.newCDPSession(tab);
await cdp.send('DOM.enable');
async function shadow(fn) {
  const { nodes } = await cdp.send('DOM.getFlattenedDocument', { depth: -1, pierce: true });
  const host = nodes.find(node => node.nodeName === 'HOLEN-VIDEO-DOWNLOAD');
  if (!host) return null;
  const { node } = await cdp.send('DOM.describeNode', { nodeId: host.nodeId, depth: 1, pierce: true });
  const { object } = await cdp.send('DOM.resolveNode', { nodeId: node.shadowRoots[0].nodeId });
  const result = await cdp.send('Runtime.callFunctionOn', {
    objectId: object.objectId, returnByValue: true, functionDeclaration: `function() { return (${fn.toString()})(this); }`,
  });
  return result.result.value;
}

const box = await tab.locator('video').boundingBox();
await tab.mouse.move(box.x + box.width / 2, box.y + box.height / 2, { steps: 4 });
await waitFor(() => shadow(root => root.querySelector('.pill').classList.contains('visible')), 'pill shows on hover', 10000);
await shadow(root => root.querySelector('.pill').click());
const rows = await waitFor(() => shadow(root => {
  const rows = [...root.querySelectorAll('.row')].map(row => row.textContent);
  return rows.some(text => text.includes('stream')) ? rows : null;
}), 'sniffed stream qualities appear', 60000).catch(async error => {
  console.log('menu was:', await shadow(root => root.querySelector('.menu').textContent));
  throw error;
});
console.log('menu rows:', rows.join(' | '));
await tab.screenshot({ path: `${here}artifacts/sniff-menu.png` });

const before = new Set(downloads().map(d => d.id));
const picked = await shadow(root => {
  const row = [...root.querySelectorAll('.row')].find(r => /288p · stream/.test(r.textContent));
  row.click();
  return row.textContent;
});
console.log('picked:', picked);
const added = await waitFor(() => downloads().find(d => !before.has(d.id)), 'Holen adds the download', 15000);
assert.match(added.fileName, /^Sniff test/, "named after the page");
assert.equal(added.source.media.page, 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8');
const done = await waitFor(() => {
  const d = downloads().find(x => x.id === added.id);
  if ('failed' in d.status) throw new Error(JSON.stringify(d.status));
  return 'completed' in d.status ? d : null;
}, 'download completes', 180000);
console.log(`PASS sniffed HLS stream downloaded: ${done.fileName} (${done.streamTotal} bytes)`);
server.close();
await context.close();
