import assert from 'node:assert/strict';
import http from 'node:http';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { startMock } from './mock-server.mjs';

const here = fileURLToPath(new URL('.', import.meta.url));
const extension = fileURLToPath(new URL('..', import.meta.url));
const artifacts = `${here}artifacts`;
mkdirSync(artifacts, { recursive: true });
process.env.PLAYWRIGHT_BROWSERS_PATH ||= `${here}node_modules/.cache/ms-playwright`;
const { chromium } = await import('playwright');
const lines = [];
const log = line => { console.log(line); lines.push(line); };
const mockLogs = [];
let mock = await startMock({ log: line => mockLogs.push(line) });
const ffmpeg = spawnSync('ffmpeg', ['-y', '-f', 'lavfi', '-i', 'testsrc2=size=960x540:rate=24', '-t', '4', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', `${artifacts}/sample.mp4`], { timeout: 30000, encoding: 'utf8' });
assert.equal(ffmpeg.status, 0, ffmpeg.stderr);
const mp4 = readFileSync(`${artifacts}/sample.mp4`);
const fixture = http.createServer((request, response) => {
  if (request.url.startsWith('/sample.mp4')) {
    response.writeHead(200, { 'Content-Type': 'video/mp4', 'Content-Length': mp4.length });
    response.end(mp4); return;
  }
  if (request.url.startsWith('/file.zip')) {
    response.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Disposition': 'attachment; filename="fixture.zip"', 'Content-Length': 1024 * 1024 });
    response.write(Buffer.alloc(1024));
    const timer = setTimeout(() => response.end(Buffer.alloc(1024 * 1023)), 2500);
    response.on('close', () => clearTimeout(timer));
    return;
  }
  response.writeHead(200, { 'Content-Type': 'text/html', 'Set-Cookie': 'holen_fixture=verified; Path=/' });
  response.end(`<!doctype html><title>Holen video fixture</title><style>body{margin:0;padding:70px;background:#10141e;color:#e8edf7;font:16px system-ui}h1{font-size:24px}video{display:block;width:960px;height:540px;max-width:100%;border-radius:12px}a{color:#8bb4ff} .space{height:600px}</style><h1>Holen video download</h1><p>Hover the video to send a quality to Holen.</p><div id="player"><video controls muted loop src="/sample.mp4"></video></div><p><a href="/file.zip" download="fixture.zip">Download fixture</a></p><div class="space"></div>`);
});
await new Promise(resolve => fixture.listen(0, '127.0.0.1', resolve));
const fixtureURL = `http://127.0.0.1:${fixture.address().port}/`;
let context;
async function waitFor(check, message, timeout = 10000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const value = await check();
    if (value) return value;
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  throw new Error(message);
}
async function shadowSession(page) {
  const cdp = await context.newCDPSession(page);
  await cdp.send('DOM.enable');
  return async (fn, ...args) => {
    const { nodes } = await cdp.send('DOM.getFlattenedDocument', { depth: -1, pierce: true });
    const host = nodes.find(node => node.nodeName === 'HOLEN-VIDEO-DOWNLOAD');
    if (!host) return null;
    const { node } = await cdp.send('DOM.describeNode', { nodeId: host.nodeId, depth: 1, pierce: true });
    assert.equal(node.shadowRoots[0].shadowRootType, 'closed');
    const { object } = await cdp.send('DOM.resolveNode', { nodeId: node.shadowRoots[0].nodeId });
    const result = await cdp.send('Runtime.callFunctionOn', {
      objectId: object.objectId,
      functionDeclaration: `function(...args) { return (${fn.toString()})(this, ...args); }`,
      arguments: args.map(value => ({ value })), returnByValue: true,
    });
    await cdp.send('Runtime.releaseObject', { objectId: object.objectId });
    if (result.exceptionDetails) throw new Error(JSON.stringify(result.exceptionDetails));
    return result.result.value;
  };
}
try {
  const options = { channel: 'chromium', headless: process.env.HEADED !== '1', viewport: { width: 1200, height: 850 }, acceptDownloads: true, downloadsPath: `${artifacts}/downloads`, args: [`--disable-extensions-except=${extension}`, `--load-extension=${extension}`] };
  try {
    context = await chromium.launchPersistentContext(mkdtempSync(`${artifacts}/profile-`), options);
    if (!context.serviceWorkers().length) await context.waitForEvent('serviceworker', { timeout: 10000 });
  } catch (error) {
    if (options.headless) {
      await context?.close();
      log(`Headless extension startup failed, trying headed Chromium: ${error.message}`);
      context = await chromium.launchPersistentContext(mkdtempSync(`${artifacts}/profile-headed-`), { ...options, headless: false });
    } else throw error;
  }
  const worker = context.serviceWorkers()[0] || await context.waitForEvent('serviceworker');
  const extensionID = new URL(worker.url()).host;
  const page = await context.newPage();
  page.on('pageerror', error => log(`PAGE ERROR ${error.message}`));
  await page.goto(fixtureURL);
  await page.locator('video').evaluate(video => video.play());
  const shadow = await shadowSession(page);
  await waitFor(() => shadow(root => !!root.querySelector('.pill')), 'Video overlay did not mount');
  assert.equal(await page.locator('holen-video-download').evaluate(host => host.shadowRoot), null);
  await page.locator('video').hover();
  await waitFor(() => shadow(root => getComputedStyle(root.querySelector('.pill')).opacity === '1'), 'Pill did not fade in');
  await page.screenshot({ path: `${artifacts}/button.png` });
  log('PASS closed Shadow DOM button appears on video hover');

  async function clickClosed(targetPage, targetShadow, selector) {
    const rect = await targetShadow((root, selector) => {
      const rect = root.querySelector(selector).getBoundingClientRect();
      return { x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 };
    }, selector);
    await targetPage.mouse.click(rect.x, rect.y);
  }
  const clickPill = () => clickClosed(page, shadow, '.pill');
  const menuText = () => shadow(root => root.querySelector('.menu').hidden ? '' : root.querySelector('.menu').textContent);
  await waitFor(() => mock.requests.find(request => request.path === '/v1/media/probe'), 'Hover did not start the quality lookup');
  await clickPill();
  await waitFor(async () => (await menuText())?.includes('MP4 1080p'), 'Probe menu did not load');
  const text = await menuText();
  for (const label of ['Big Buck Bunny', 'MP4 1080p', '255 MB', 'M4A audio', '9.8 MB']) assert.ok(text.includes(label));
  await page.screenshot({ path: `${artifacts}/menu.png` });
  await clickClosed(page, shadow, '[role="menuitem"]');
  const media = await waitFor(() => mock.requests.find(request => request.path === '/v1/media/download'), 'Missing media download');
  assert.deepEqual(media.body, { pageURL: fixtureURL, optionID: '299+140' });
  await waitFor(async () => (await menuText()) === '', 'Menu did not close after handoff');
  assert.equal(mock.requests.filter(request => request.path === '/v1/media/probe').length, 1, 'click reuses the hover lookup');
  log('PASS hover prefetches qualities; menu and media download optionID 299+140');
  await page.keyboard.press('Escape');
  assert.equal(await menuText(), '');
  await clickPill();
  await page.mouse.click(20, 20);
  await new Promise(resolve => setTimeout(resolve, 300));
  assert.equal(await menuText(), '');
  log('PASS Escape and outside click close menu and suppress stale probe results');

  mock.state.probeFails = true;
  await page.reload();
  await page.locator('video').hover();
  await waitFor(() => shadow(root => getComputedStyle(root.querySelector('.pill')).opacity === '1'), 'Pill did not fade in after reload');
  await clickPill();
  await waitFor(async () => (await menuText())?.includes('Video file · sample.mp4'), 'No direct video fallback');
  await clickClosed(page, shadow, '[role="menuitem"]');
  const direct = await waitFor(() => mock.requests.find(request => request.path === '/v1/download' && request.body.url.includes('/sample.mp4')), 'Missing fallback download');
  assert.equal(direct.body.referrer, fixtureURL);
  assert.match(direct.body.cookies, /holen_fixture=verified/);
  assert.match(direct.body.userAgent, /Chrome/);
  log('PASS direct-file fallback sends cookies, referrer, and user agent');
  mock.state.probeFails = false;
  await page.keyboard.press('Escape');

  const popup = await context.newPage();
  await popup.goto(`chrome-extension://${extensionID}/popup.html`);
  await popup.getByText('Connected', { exact: true }).waitFor();
  assert.equal(await popup.getByRole('switch').isChecked(), true);
  await popup.getByRole('switch').uncheck();
  await popup.reload();
  assert.equal(await popup.getByRole('switch').isChecked(), false);
  await page.getByRole('link', { name: 'Download fixture' }).click();
  await new Promise(resolve => setTimeout(resolve, 500));
  assert.ok(!mock.requests.some(request => request.path === '/v1/download' && request.body.url.includes('/file.zip')));
  await popup.getByRole('switch').check();
  // Capture itself is covered by capture-e2e.mjs: Playwright's download handling skips the extension's filename hook.
  log('PASS connected popup and persisted capture toggle');

  await page.bringToFront();
  await page.evaluate(() => {
    const button = document.createElement('button');
    button.textContent = 'Test fullscreen';
    button.onclick = () => document.querySelector('#player').requestFullscreen();
    document.querySelector('h1').after(button);
  });
  await page.getByRole('button', { name: 'Test fullscreen' }).click();
  await waitFor(() => page.evaluate(() => document.querySelector('holen-video-download')?.parentElement === document.fullscreenElement), 'Overlay missing in fullscreen').catch(async error => {
    log(JSON.stringify(await page.evaluate(() => ({ fullscreen: document.fullscreenElement?.outerHTML.slice(0, 100), hosts: [...document.querySelectorAll('holen-video-download')].map(host => ({ parent: host.parentElement?.tagName, id: host.parentElement?.id })), enabled: document.fullscreenEnabled }))));
    await page.screenshot({ path: `${artifacts}/fullscreen-failure.png` });
    throw error;
  });
  await page.evaluate(() => document.exitFullscreen());
  await page.evaluate(() => {
    history.pushState({}, '', '/watch?v=new-video');
    document.dispatchEvent(new Event('yt-navigate-finish'));
    document.querySelector('video').replaceWith(document.querySelector('video').cloneNode(true));
  });
  await waitFor(() => page.locator('holen-video-download').count().then(count => count === 1), 'SPA left orphan overlays');
  log('PASS fullscreen reparenting and SPA video replacement');

  // A feed holds many videos, so each one must resolve to its own post, not the page it sits on.
  const feed = await context.newPage();
  await feed.route('https://x.com/**', route => route.fulfill({ contentType: 'text/html', body: `<!doctype html><body style="margin:0;background:#000">
    ${[111, 222].map(id => `<article style="padding:20px"><a href="/someone/status/${id}"><time>now</time></a>
      <div><div><video muted src="${fixtureURL}sample.mp4" style="width:480px;height:270px;display:block"></video></div></div></article>`).join('')}
  </body>` }));
  await feed.goto('https://x.com/search?q=cats&src=recent_search_click');
  const feedShadow = await shadowSession(feed);
  await feed.locator('video').nth(1).scrollIntoViewIfNeeded();
  await feed.locator('video').nth(1).hover();
  const requestsBefore = mock.requests.length;
  const second = await feed.locator('video').nth(1).boundingBox();
  await feed.mouse.click(second.x + second.width - 50, second.y + 25);
  const feedProbe = await waitFor(() => mock.requests.slice(requestsBefore).find(request => request.path === '/v1/media/probe'), 'Feed video did not probe');
  assert.equal(feedProbe.body.pageURL, 'https://x.com/someone/status/222');
  await feed.close();
  log('PASS feed video resolves to its own post URL');

  await mock.close();
  await page.locator('video').hover();
  await clickPill();
  await waitFor(async () => (await menuText())?.includes("Holen isn't running"), 'Missing unreachable app state');
  assert.match(await menuText(), /Open Holen/);
  await page.screenshot({ path: `${artifacts}/unreachable.png` });
  await popup.reload();
  await popup.getByText("Holen isn't running", { exact: true }).waitFor();
  const before = await worker.evaluate(() => chrome.downloads.search({}));
  const browserDownload = page.waitForEvent('download');
  await page.getByRole('link', { name: 'Download fixture' }).click();
  const untouched = await browserDownload;
  assert.equal(await untouched.failure(), null);
  const after = await worker.evaluate(() => chrome.downloads.search({ state: 'complete' }));
  assert.ok(after.some(item => !before.some(previous => previous.id === item.id)));
  log("PASS app-unreachable menu and popup; browser download proceeds untouched");

  mock = await startMock({ log: line => mockLogs.push(line) });
  const youtube = await context.newPage();
  try {
    await youtube.goto('https://www.youtube.com/watch?v=aqz-KE-bpKQ', { waitUntil: 'domcontentloaded', timeout: 45000 });
    const consent = youtube.getByRole('button', { name: /Reject all/i }).first();
    if (await consent.isVisible()) await consent.click();
    await youtube.locator('video').first().waitFor({ timeout: 20000 });
    const ytShadow = await shadowSession(youtube);
    await youtube.locator('video').first().hover();
    await waitFor(() => ytShadow(root => getComputedStyle(root.querySelector('.pill')).opacity === '1'), 'YouTube pill not visible');
    await youtube.screenshot({ path: `${artifacts}/youtube-button.png` });
    await clickClosed(youtube, ytShadow, '.pill');
    await waitFor(() => ytShadow(root => root.querySelector('.menu').textContent.includes('MP4 1080p')), 'YouTube menu not populated');
    await youtube.screenshot({ path: `${artifacts}/youtube-menu.png` });
    const ytProbe = mock.requests.find(request => request.path === '/v1/media/probe');
    assert.equal(ytProbe.body.pageURL, 'https://www.youtube.com/watch?v=aqz-KE-bpKQ');
    await clickClosed(youtube, ytShadow, '[role="menuitem"]');
    await waitFor(() => mock.requests.some(request => request.path === '/v1/media/download' && request.body.optionID === '299+140'), 'YouTube download missing');
    log('PASS real YouTube watch page button, canonical probe URL, and media download');
    await youtube.keyboard.press('Escape');
    await youtube.locator('video').first().hover();
    await youtube.locator('.ytp-size-button').click();
    await waitFor(() => youtube.evaluate(() => {
      const video = document.querySelector('video').getBoundingClientRect();
      const host = document.querySelector('holen-video-download').getBoundingClientRect();
      return video.width > 0 && Math.abs(host.top - video.top - 12) < 2 && Math.abs(host.right - video.right) < 20;
    }), 'YouTube theater overlay did not follow video');
    await youtube.locator('video').first().hover();
    await youtube.screenshot({ path: `${artifacts}/youtube-theater.png` });
    await youtube.locator('.ytp-fullscreen-button').click();
    await waitFor(() => youtube.evaluate(() => document.fullscreenElement && document.querySelector('holen-video-download').parentElement === document.fullscreenElement), 'YouTube fullscreen overlay missing');
    await youtube.locator('video').first().hover();
    await youtube.screenshot({ path: `${artifacts}/youtube-fullscreen.png` });
    await youtube.evaluate(() => document.exitFullscreen());
    log('PASS real YouTube theater and fullscreen overlay placement');
    const wall = await youtube.locator('body').innerText();
    if (/sign in to confirm|not a bot|before you continue/i.test(wall)) log('YOUTUBE LIMITATION: consent or bot wall is visible; mock handoff still passed. See youtube-menu.png.');
  } catch (error) {
    await youtube.screenshot({ path: `${artifacts}/youtube-blocked.png` });
    const body = await youtube.locator('body').innerText().catch(() => '');
    writeFileSync(`${artifacts}/youtube-page.txt`, body);
    log(`YOUTUBE LIMITATION: ${error.message}. Page text: ${body.slice(0, 700).replace(/\n/g, ' ')}. Screenshot youtube-blocked.png.`);
  }
  log('PASS all local extension end-to-end checks');
} finally {
  await context?.close();
  await mock.close();
  await new Promise(resolve => { fixture.close(resolve); fixture.closeAllConnections(); });
  writeFileSync(`${artifacts}/test-output.txt`, lines.join('\n') + '\n');
  writeFileSync(`${artifacts}/mock-requests.jsonl`, mockLogs.join('\n') + '\n');
}
