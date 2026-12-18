// Browser-download capture with "Ask where to save each file" on. Playwright takes over downloads the moment
// it attaches (and the extension's filename hook then never runs), so the page starts its own download and
// Playwright attaches only afterwards to inspect the result.
// Passes when the mock app receives the file and Chromium never shows its Save dialog.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import http from 'node:http';
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { startMock } from './mock-server.mjs';

const here = fileURLToPath(new URL('.', import.meta.url));
const extension = fileURLToPath(new URL('..', import.meta.url));
process.env.PLAYWRIGHT_BROWSERS_PATH ||= `${here}node_modules/.cache/ms-playwright`;
const { chromium } = await import('playwright');

async function waitFor(check, message, timeout = 10000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const value = await check();
    if (value) return value;
    await new Promise(resolve => setTimeout(resolve, 200));
  }
  throw new Error(message);
}

const mock = await startMock({ log: () => {} });
const files = http.createServer((request, response) => {
  if (request.url === '/file.zip') {
    response.writeHead(200, { 'Content-Type': 'application/zip', 'Content-Disposition': 'attachment; filename="fixture.zip"', 'Content-Length': 4096 });
    return response.end(Buffer.alloc(4096));
  }
  const delay = request.url === '/again' ? 500 : 3000;
  response.writeHead(200, { 'Content-Type': 'text/html' }).end(`<a id="get" href="/file.zip">Download fixture</a><script>setTimeout(() => document.getElementById('get').click(), ${delay})</script>`);
});
await new Promise(resolve => files.listen(0, '127.0.0.1', resolve));
const origin = `http://127.0.0.1:${files.address().port}`;

const profile = mkdtempSync(`${tmpdir()}/holen-capture-`);
mkdirSync(`${profile}/Default`, { recursive: true });
writeFileSync(`${profile}/Default/Preferences`, JSON.stringify({ download: { prompt_for_download: true, default_directory: profile } }));
const browser = spawn(chromium.executablePath(), [
  `--user-data-dir=${profile}`, `--disable-extensions-except=${extension}`, `--load-extension=${extension}`,
  '--remote-debugging-port=9333', '--no-first-run', '--no-default-browser-check', `${origin}/`,
], { stdio: 'ignore' });

try {
  const captured = await waitFor(() => mock.requests.find(r => r.path === '/v1/download' && r.body.url.endsWith('/file.zip')), 'Holen receives the download', 20000);
  const cdp = await chromium.connectOverCDP('http://127.0.0.1:9333');
  const context = cdp.contexts()[0];
  const worker = await waitFor(async () => {
    for (const candidate of context.serviceWorkers()) {
      if (await candidate.evaluate(() => chrome.runtime.getManifest().name).catch(() => '') === 'Holen') return candidate;
    }
  }, 'Holen extension loads');
  assert.equal(captured.body.fileName, 'fixture.zip', 'uses the name from Content-Disposition');
  await waitFor(async () => (await worker.evaluate(() => chrome.downloads.search({}))).length === 0, 'browser download erased');
  // A Save panel is a second on-screen window of the browser.
  await new Promise(resolve => setTimeout(resolve, 1500));
  const windows = Number(execFileSync('swift', [`${here}windows.swift`, 'Google Chrome for Testing'], { encoding: 'utf8' }).trim());
  execFileSync('screencapture', ['-x', `${here}artifacts/capture-screen.png`]);
  assert.equal(windows, 1, `no Save panel (browser windows on screen: ${windows})`);
  console.log('PASS browser download captured before the Save dialog, named fixture.zip');

  await cdp.close();
} finally {
  browser.kill();
  files.close();
}
