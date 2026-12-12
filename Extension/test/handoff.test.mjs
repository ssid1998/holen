import assert from 'node:assert/strict';
import { existsSync, readFileSync, statSync } from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const BACKGROUND_PATH = process.env.STOW_BACKGROUND || new URL('../background.js', import.meta.url).pathname;
const CONTENT_PATH = new URL('../content.js', import.meta.url).pathname;
const backgroundSource = readFileSync(BACKGROUND_PATH, 'utf8');
const contentSource = readFileSync(CONTENT_PATH, 'utf8');

/**
 * Creates an isolated VM harness for Extension/background.js with mocked
 * chrome.* APIs, fetch, navigator, and synthetic download tracking.
 */
function createExtensionHarness({
  initialStorage = { capture: true, authToken: 'test-token', mediaEnabled: false, sourceAppOverride: 'Auto' },
  userAgent = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/130.0.0.0 Safari/537.36',
  userAgentData = undefined,
  searchShim = false,
  extensionURL = 'chrome-extension://mock-extension-id/',
  isBrave = false,
  cookies = [{ name: 'sid', value: 'abc123', domain: 'example.com', path: '/', secure: true }],
  storageGetError = null,
  cancelError = null,
  openPopupError = null,
  fetchHandler = null,
  omitWebKitUnsupported = false,
} = {}) {
  const localStore = new Map(Object.entries(initialStorage));
  const sessionStore = new Map();
  const alarmListeners = [];
  const createdAlarms = [];
  const listeners = {
    onInstalled: [],
    onStartup: [],
    onMessage: [],
    onDeterminingFilename: [],
    contextMenuClicked: [],
    webRequestHeaders: [],
    tabUpdated: [],
    tabRemoved: [],
  };

  const stowRequests = [];
  const browserDownloads = new Map(); // id -> { item, state: 'pending' | 'suggested' | 'cancelled' | 'erased' }
  const openPopupCalls = [];
  const openedTabs = [];
  const logs = [];

  const chrome = {
    runtime: {
      id: 'mock-extension-id',
      getURL: (path = '') => `${extensionURL}${path}`,
      onInstalled: { addListener: fn => listeners.onInstalled.push(fn) },
      onStartup: { addListener: fn => listeners.onStartup.push(fn) },
      onMessage: { addListener: fn => listeners.onMessage.push(fn) },
    },
    alarms: omitWebKitUnsupported ? undefined : {
      create(name, info) { createdAlarms.push({ name, info }); },
      onAlarm: { addListener: fn => alarmListeners.push(fn) },
    },
    storage: {
      local: {
        async get(keys) {
          if (storageGetError) throw storageGetError;
          if (typeof keys === 'string') {
            return localStore.has(keys) ? { [keys]: localStore.get(keys) } : {};
          }
          const out = {};
          const list = Array.isArray(keys) ? keys : Object.keys(keys || {});
          for (const k of list) {
            if (localStore.has(k)) out[k] = localStore.get(k);
          }
          return out;
        },
        async set(obj) {
          for (const [k, v] of Object.entries(obj)) localStore.set(k, v);
        },
        async remove(keys) {
          for (const k of (Array.isArray(keys) ? keys : [keys])) localStore.delete(k);
        },
      },
      session: omitWebKitUnsupported ? undefined : {
        async get(keys) {
          if (typeof keys === 'string') {
            return sessionStore.has(keys) ? { [keys]: sessionStore.get(keys) } : {};
          }
          const out = {};
          for (const k of (Array.isArray(keys) ? keys : Object.keys(keys || {}))) {
            if (sessionStore.has(k)) out[k] = sessionStore.get(k);
          }
          return out;
        },
        async set(obj) {
          for (const [k, v] of Object.entries(obj)) sessionStore.set(k, v);
        },
        async remove(keys) {
          for (const k of (Array.isArray(keys) ? keys : [keys])) sessionStore.delete(k);
        },
      },
    },
    contextMenus: {
      async removeAll() {},
      create() {},
      onClicked: { addListener: fn => listeners.contextMenuClicked.push(fn) },
    },
    downloads: omitWebKitUnsupported ? {} : {
      onDeterminingFilename: { addListener: fn => listeners.onDeterminingFilename.push(fn) },
      async cancel(id) {
        if (cancelError) throw cancelError;
        const entry = browserDownloads.get(id);
        if (entry) entry.state = 'cancelled';
      },
      async erase({ id }) {
        const entry = browserDownloads.get(id);
        if (entry) entry.state = 'erased';
      },
    },
    cookies: {
      async getAll() {
        return cookies;
      },
    },
    tabs: {
      async create(opts) {
        openedTabs.push(opts);
        return { id: openedTabs.length, ...opts };
      },
      onUpdated: { addListener: fn => listeners.tabUpdated.push(fn) },
      onRemoved: { addListener: fn => listeners.tabRemoved.push(fn) },
    },
    action: {
      async openPopup() {
        openPopupCalls.push(Date.now());
        if (openPopupError) throw openPopupError;
      },
    },
    webRequest: omitWebKitUnsupported ? undefined : {
      onHeadersReceived: { addListener: fn => listeners.webRequestHeaders.push(fn) },
    },
  };

  async function defaultFetch(url, init = {}) {
    const parsed = new URL(url);
    const body = init.body ? JSON.parse(init.body) : undefined;
    const entry = { method: init.method || 'GET', path: parsed.pathname, headers: init.headers || {}, body };
    stowRequests.push(entry);

    if (fetchHandler) {
      return fetchHandler(entry, init);
    }
    if (parsed.pathname === '/v1/ping') {
      return { ok: true, status: 200, async json() { return { app: 'Stow', mediaEnabled: true }; } };
    }
    if (parsed.pathname === '/v1/download') {
      return { ok: true, status: 200, async json() { return { ok: true }; } };
    }
    return { ok: false, status: 404, async json() { return { error: 'Not found' }; } };
  }

  const context = vm.createContext({
    chrome,
    fetch: defaultFetch,
    __searchShim: searchShim,
    navigator: {
      userAgent,
      userAgentData,
      brave: isBrave ? { isBrave: async () => true } : undefined,
    },
    URL,
    AbortSignal,
    console: {
      info: (...args) => logs.push(['info', ...args]),
      warn: (...args) => logs.push(['warn', ...args]),
      error: (...args) => logs.push(['error', ...args]),
      log: (...args) => logs.push(['log', ...args]),
    },
    Promise,
    Object,
    String,
    Boolean,
    Number,
    Date,
    Math,
    crypto: globalThis.crypto,
    setTimeout,
    clearTimeout,
  });

  vm.runInContext(backgroundSource, context, { filename: BACKGROUND_PATH });

  async function triggerDownload(item, { waitMs = 30 } = {}) {
    assert.equal(listeners.onDeterminingFilename.length, 1, 'Expected one onDeterminingFilename listener');
    const state = { item, state: 'pending', suggestCalls: 0 };
    browserDownloads.set(item.id, state);

    let settledResolve;
    const settled = new Promise(r => { settledResolve = r; });

    const suggest = () => {
      state.suggestCalls += 1;
      if (state.state === 'pending') state.state = 'suggested';
      settledResolve('suggested');
    };

    const ret = listeners.onDeterminingFilename[0](item, suggest);
    assert.equal(ret, true, 'onDeterminingFilename must return true for async suggest');

    // Wait briefly for async handOff + cancel/erase or suggest to complete
    await Promise.race([
      settled,
      new Promise(r => setTimeout(r, waitMs)),
    ]);
    // Extra microtask flush for cancel().then(erase)
    await new Promise(r => setTimeout(r, 10));
    return state;
  }

  async function sendRuntimeMessage(message, senderId = 'mock-extension-id') {
    assert.equal(listeners.onMessage.length, 1);
    return new Promise((resolve, reject) => {
      let responded = false;
      const ret = listeners.onMessage[0](message, { id: senderId, tab: { id: 1 } }, res => {
        responded = true;
        resolve(res);
      });
      if (!ret) {
        reject(new Error('Listener did not return true (ignored message)'));
      }
      setTimeout(() => {
        if (!responded) reject(new Error('Timed out waiting for runtime.onMessage response'));
      }, 3000);
    });
  }

  return {
    localStore,
    stowRequests,
    browserDownloads,
    openPopupCalls,
    logs,
    listeners,
    alarmListeners,
    createdAlarms,
    triggerDownload,
    sendRuntimeMessage,
  };
}

test('Accepted handoff: forwards metadata, cancels and erases browser download and completes filename decision', async () => {
  const h = createExtensionHarness();
  const state = await h.triggerDownload({
    id: 101,
    url: 'https://cdn.example.com/files/archive.zip',
    finalUrl: 'https://cdn.example.com/v2/archive.zip',
    filename: '/Users/mock/Downloads/archive.zip',
    referrer: 'https://example.com/downloads',
    mime: 'application/zip',
  });

  assert.equal(state.suggestCalls, 1, 'suggest() must be called exactly once when Holen accepts');
  assert.equal(state.state, 'erased', 'Browser download should be cancelled and erased');

  const downloads = h.stowRequests.filter(r => r.path === '/v1/download');
  assert.equal(downloads.length, 1, 'Exactly one /v1/download request expected');
  assert.equal(downloads[0].headers['X-Stow-Client'], 'extension');
  assert.equal(downloads[0].headers.Authorization, 'Bearer test-token');
  assert.equal(downloads[0].body.url, 'https://cdn.example.com/v2/archive.zip');
  assert.equal(downloads[0].body.fileName, 'archive.zip');
  assert.equal(downloads[0].body.referrer, 'https://example.com/downloads');
  assert.equal(downloads[0].body.mime, 'application/zip');
  assert.equal(downloads[0].body.sourceApp, 'Chrome');
  assert.equal(downloads[0].body.cookies, 'sid=abc123');
});

test('Denied handoff (401 unpaired, 422 verify rejected, 500 error): calls suggest() and keeps browser download', async () => {
  for (const status of [401, 422, 500]) {
    const h = createExtensionHarness({
      fetchHandler: async entry => {
        if (entry.path === '/v1/ping') {
          return { ok: true, status: 200, async json() { return { app: 'Stow', mediaEnabled: false }; } };
        }
        return { ok: false, status, async json() { return { error: `Denied ${status}` }; } };
      },
    });

    const state = await h.triggerDownload({
      id: 200 + status,
      url: `https://example.com/file-${status}.dmg`,
      filename: `file-${status}.dmg`,
      referrer: 'https://example.com/',
      mime: 'application/x-apple-diskimage',
    });

    assert.equal(state.suggestCalls, 1, `status ${status}: suggest() must be called so download is not lost`);
    assert.equal(state.state, 'suggested', `status ${status}: browser download must remain active`);
  }
});

test('Offline & unpaired handling: network error, timeout, and missing token all fall back to suggest()', async () => {
  // 1. Network error (Stow not running)
  const hOffline = createExtensionHarness({
    fetchHandler: async () => { throw new TypeError('fetch failed: ECONNREFUSED'); },
  });
  const s1 = await hOffline.triggerDownload({
    id: 301,
    url: 'https://example.com/offline.pdf',
    filename: 'offline.pdf',
    mime: 'application/pdf',
  });
  assert.equal(s1.suggestCalls, 1);
  assert.equal(s1.state, 'suggested');

  // 2. Timeout / AbortError
  const hTimeout = createExtensionHarness({
    fetchHandler: async () => {
      const err = new Error('The operation was aborted due to timeout');
      err.name = 'TimeoutError';
      throw err;
    },
  });
  const s2 = await hTimeout.triggerDownload({
    id: 302,
    url: 'https://example.com/slow.pdf',
    filename: 'slow.pdf',
    mime: 'application/pdf',
  });
  assert.equal(s2.suggestCalls, 1);
  assert.equal(s2.state, 'suggested');

  // 3. Missing authToken (unpaired)
  const hUnpaired = createExtensionHarness({
    initialStorage: { capture: true, authToken: '' },
  });
  const s3 = await hUnpaired.triggerDownload({
    id: 303,
    url: 'https://example.com/unpaired.pdf',
    filename: 'unpaired.pdf',
    mime: 'application/pdf',
  });
  assert.equal(s3.suggestCalls, 1);
  assert.equal(s3.state, 'suggested');
  assert.equal(hUnpaired.stowRequests.length, 0, 'Should not hit network when authToken is empty');
});

test('Capture disabled and non-HTTP URLs bypass Stow and call suggest()', async () => {
  const hDisabled = createExtensionHarness({
    initialStorage: { capture: false, authToken: 'test-token' },
  });
  const s1 = await hDisabled.triggerDownload({
    id: 401,
    url: 'https://example.com/doc.pdf',
    filename: 'doc.pdf',
  });
  assert.equal(s1.suggestCalls, 1);
  assert.equal(hDisabled.stowRequests.length, 0);

  const hBlob = createExtensionHarness();
  const s2 = await hBlob.triggerDownload({
    id: 402,
    url: 'blob:https://example.com/1234-5678',
    filename: 'export.csv',
  });
  assert.equal(s2.suggestCalls, 1);
  assert.equal(hBlob.stowRequests.length, 0);
});

test('Duplicate handling: concurrent onDeterminingFilename for same item.id should not send duplicate /v1/download', async () => {
  const h = createExtensionHarness({
    fetchHandler: async entry => {
      await new Promise(r => setTimeout(r, 15));
      if (entry.path === '/v1/ping') return { ok: true, status: 200, async json() { return { mediaEnabled: false }; } };
      return { ok: true, status: 200, async json() { return { ok: true }; } };
    },
  });

  const item = {
    id: 501,
    url: 'https://example.com/dup.zip',
    filename: 'dup.zip',
    mime: 'application/zip',
  };

  await Promise.all([
    h.triggerDownload(item, { waitMs: 60 }),
    h.triggerDownload(item, { waitMs: 60 }),
  ]);

  const dlCalls = h.stowRequests.filter(r => r.path === '/v1/download');
  assert.equal(dlCalls.length, 1, `Expected 1 /v1/download for duplicate item.id, got ${dlCalls.length}`);
});

test('Lost/hung download guard: storage.local.get rejection must still call suggest() without hanging', async () => {
  const h = createExtensionHarness({
    storageGetError: new Error('Simulated storage corruption'),
  });

  const state = await h.triggerDownload({
    id: 601,
    url: 'https://example.com/hang.zip',
    filename: 'hang.zip',
  }, { waitMs: 40 });

  assert.equal(state.suggestCalls, 1, 'suggest() must be called even if storage.local.get rejects');
  assert.equal(state.state, 'suggested', 'Download must not remain hung in pending state');
});

test('Missing item.filename still hands off using URL pathname instead of dropping to browser', async () => {
  const h = createExtensionHarness();
  const state = await h.triggerDownload({
    id: 602,
    url: 'https://example.com/no-name.bin',
    mime: 'application/octet-stream',
  });

  assert.equal(h.stowRequests.filter(r => r.path === '/v1/download').length, 1, 'Expected handoff using URL filename fallback');
  assert.equal(state.state, 'erased');
});

test('Context menu & runtime messages: pair, auth rejection, offline openPopup, and external sender rejection', async () => {
  const h = createExtensionHarness({
    initialStorage: { capture: true, authToken: '' },
    fetchHandler: async entry => {
      if (entry.path === '/v1/pair') {
        return { ok: true, status: 200, async json() { return { token: 'paired-xyz', mediaEnabled: true }; } };
      }
      if (entry.path === '/v1/ping') {
        return { ok: true, status: 200, async json() { return { mediaEnabled: true }; } };
      }
      return { ok: true, status: 200, async json() { return { ok: true }; } };
    },
  });

  // External sender must be ignored
  await assert.rejects(
    () => h.sendRuntimeMessage({ type: 'ping' }, 'evil-extension-id'),
    /Listener did not return true/,
  );

  // Pair succeeds and persists token + mediaEnabled
  const pairRes = await h.sendRuntimeMessage({ type: 'pair', pairingCode: '123456' });
  assert.equal(pairRes.ok, true);
  assert.equal(h.localStore.get('authToken'), 'paired-xyz');
  assert.equal(h.localStore.get('mediaEnabled'), true);

  // Context menu click with valid token sends /v1/download
  await h.listeners.contextMenuClicked[0](
    { menuItemId: 'stow-download', linkUrl: 'https://example.com/ctx.tar.gz', pageUrl: 'https://example.com/' },
    { url: 'https://example.com/' },
  );
  assert.equal(h.stowRequests.filter(r => r.path === '/v1/download').length, 1);
  assert.equal(h.openPopupCalls.length, 0);

  // Context menu click when Stow is offline opens popup
  const hOffline = createExtensionHarness({
    fetchHandler: async () => { throw new TypeError('ECONNREFUSED'); },
  });
  await hOffline.listeners.contextMenuClicked[0](
    { menuItemId: 'stow-download', linkUrl: 'https://example.com/ctx-offline.tar.gz', pageUrl: 'https://example.com/' },
    { url: 'https://example.com/' },
  );
  assert.equal(hOffline.openPopupCalls.length, 1);
});

test('Browser cancellation failure returns control to the browser', async () => {
  const h = createExtensionHarness({cancelError: new Error('Already completed')});
  const result = await h.triggerDownload({id: 1003, url: 'https://example.invalid/sample.txt'});
  assert.equal(result.suggestCalls, 1);
});

test('Search browser detection and sourceAppOverride work on handoff', async () => {
  const hUA = createExtensionHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Search/1.0 Chrome/130.0.0.0 Safari/537.36',
  });
  await hUA.triggerDownload({ id: 1004, url: 'https://example.com/search.pdf', filename: 'search.pdf' });
  const uaReq = hUA.stowRequests.find(r => r.path === '/v1/download');
  assert.equal(uaReq.body.sourceApp, 'Search');

  const hOverride = createExtensionHarness({
    initialStorage: { capture: true, authToken: 'test-token', sourceAppOverride: 'Search' },
  });
  await hOverride.triggerDownload({ id: 1005, url: 'https://example.com/search2.pdf', filename: 'search2.pdf' });
  const overrideReq = hOverride.stowRequests.find(r => r.path === '/v1/download');
  assert.equal(overrideReq.body.sourceApp, 'Search');

  // Search uses WebKit Safari UA with chrome-extension:// origin
  const hWebKitSearch = createExtensionHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15',
    extensionURL: 'chrome-extension://olpnlnlpgigifiifhfhncpdnndnpggkj/',
  });
  const clickRes = await hWebKitSearch.sendRuntimeMessage({
    type: 'captureClick',
    url: 'https://huggingface.co/mlx-community/Nanbeige4.3-3B-oQ8e/resolve/main/model.safetensors?download=true',
    referrer: 'https://huggingface.co/mlx-community/Nanbeige4.3-3B-oQ8e/tree/main',
    fileName: 'model.safetensors',
  });
  assert.equal(clickRes.ok, true);
  assert.equal(clickRes.data.taken, true);
  const clickReq = hWebKitSearch.stowRequests.find(r => r.path === '/v1/download');
  assert.equal(clickReq.body.sourceApp, 'Search');
  assert.equal(clickReq.body.fileName, 'model.safetensors');
});

test('content.js captures download link clicks in Search (WebKit) and falls back cleanly on rejection', async () => {
  function runContentHarness({ userAgent, sendMessage }) {
    const docListeners = new Map();
    const sentMessages = [];
    const fallbackClicks = [];
    const documentElement = {};
    const anchor = {
      href: 'https://huggingface.co/mlx-community/Nanbeige4.3-3B-oQ8e/resolve/main/model.safetensors?download=true',
      isConnected: true,
      hasAttribute: name => name === 'download',
      getAttribute: name => (name === 'download' ? '' : null),
      closest: () => anchor,
      click() {
        const ev = {
          button: 0,
          defaultPrevented: false,
          target: anchor,
          preventDefault() { this.defaultPrevented = true; },
        };
        for (const fn of (docListeners.get('click') || [])) fn(ev);
        if (!ev.defaultPrevented) fallbackClicks.push(anchor.href);
      },
    };
    class Element {}
    Object.setPrototypeOf(anchor, Element.prototype);

    const context = vm.createContext({
      Element,
      URL,
      location: { href: 'https://huggingface.co/mlx-community/Nanbeige4.3-3B-oQ8e/tree/main', assign() {} },
      navigator: { userAgent },
      document: {
        documentElement,
        addEventListener: (type, fn) => {
          if (!docListeners.has(type)) docListeners.set(type, []);
          docListeners.get(type).push(fn);
        },
        querySelectorAll: () => [],
      },
      addEventListener() {},
      MutationObserver: class { observe() {} },
      ResizeObserver: class { observe() {} disconnect() {} },
      requestAnimationFrame: () => 0,
      chrome: {
        storage: {
          local: { get: async () => ({ mediaEnabled: false, capture: true, authToken: 'tok' }) },
          onChanged: { addListener() {} },
        },
        runtime: {
          sendMessage: async msg => {
            sentMessages.push(msg);
            return sendMessage(msg);
          },
        },
      },
      Promise,
      Set,
      Map,
      Object,
      Boolean,
      setTimeout,
      clearTimeout,
    });
    vm.runInContext(contentSource, context, { filename: CONTENT_PATH });
    return { docListeners, sentMessages, fallbackClicks, anchor };
  }

  // 1. Search (WebKit UA): prevents browser download and hands off via captureClick
  const taken = runContentHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15',
    sendMessage: async msg => (msg.type === 'captureClick' ? { ok: true, data: { taken: true } } : { ok: true, data: { mediaEnabled: false } }),
  });
  await new Promise(r => setTimeout(r, 10));
  const evTaken = { button: 0, defaultPrevented: false, target: taken.anchor, preventDefault() { this.defaultPrevented = true; } };
  for (const fn of (taken.docListeners.get('click') || [])) fn(evTaken);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(evTaken.defaultPrevented, true);
  assert.equal(taken.sentMessages.some(m => m.type === 'captureClick' && m.fileName === 'model.safetensors'), true);
  assert.equal(taken.fallbackClicks.length, 0);

  // 2. Search fallback when Holen rejects: replays click without re-intercepting
  const rejected = runContentHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15',
    sendMessage: async msg => (msg.type === 'captureClick' ? { ok: false, code: 'api', error: 'Denied' } : { ok: true, data: { mediaEnabled: false } }),
  });
  await new Promise(r => setTimeout(r, 10));
  const evRejected = { button: 0, defaultPrevented: false, target: rejected.anchor, preventDefault() { this.defaultPrevented = true; } };
  for (const fn of (rejected.docListeners.get('click') || [])) fn(evRejected);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(rejected.fallbackClicks.length, 1);

  // 3. Chrome UA: does not attach click interceptor (leaves downloads to onDeterminingFilename)
  const chromeHarness = runContentHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/130.0.0.0 Safari/537.36',
    sendMessage: async () => ({ ok: true, data: { mediaEnabled: false } }),
  });
  await new Promise(r => setTimeout(r, 10));
  assert.equal(chromeHarness.docListeners.has('click'), false);

  // 4. WebKit without Safari token (AppleWebKit only) still intercepts ?dl=1 and .whl links
  const customWebKit = runContentHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15',
    sendMessage: async msg => (msg.type === 'captureClick' ? { ok: true, data: { taken: true } } : { ok: true, data: { mediaEnabled: false } }),
  });
  await new Promise(r => setTimeout(r, 10));
  customWebKit.anchor.href = 'https://files.example.com/pkg/model-1.0-py3-none-any.whl?dl=1';
  customWebKit.anchor.hasAttribute = () => false;
  customWebKit.anchor.getAttribute = () => null;
  const evWhl = { button: 0, defaultPrevented: false, target: customWebKit.anchor, preventDefault() { this.defaultPrevented = true; } };
  for (const fn of (customWebKit.docListeners.get('click') || [])) fn(evWhl);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(evWhl.defaultPrevented, true);
  assert.equal(customWebKit.sentMessages.some(m => m.type === 'captureClick' && m.fileName === 'model-1.0-py3-none-any.whl'), true);
});

test('Safari/WebKit background loads cleanly when Chrome-only APIs are omitted and tags safari-web-extension:// as Safari', async () => {
  const hSafari = createExtensionHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15',
    extensionURL: 'safari-web-extension://com.siddhanth.stow.extension/',
    omitWebKitUnsupported: true,
  });

  const sniffed = await hSafari.sendRuntimeMessage({ type: 'sniffed' });
  assert.equal(sniffed.ok, true);
  assert.deepEqual(Array.from(sniffed.data), []);

  const res = await hSafari.sendRuntimeMessage({
    type: 'captureClick',
    url: 'https://example.com/release.dmg',
    referrer: 'https://example.com/',
    fileName: 'release.dmg',
  });
  assert.equal(res.ok, true);
  assert.equal(res.data.taken, true);
  const req = hSafari.stowRequests.find(r => r.path === '/v1/download');
  assert.equal(req.body.sourceApp, 'Safari');
});

test('Extension sends automatic browserName/instanceID on pair & ping (ignoring sourceAppOverride), supports heartbeat, and clears revoked token on 401', async () => {
  let rejectNextPing = false;
  const h = createExtensionHarness({
    initialStorage: { capture: true, authToken: '', sourceAppOverride: 'Arc' },
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36',
    fetchHandler: async entry => {
      if (entry.path === '/v1/pair') {
        return { ok: true, status: 200, async json() { return { token: 'tok-123', mediaEnabled: false }; } };
      }
      if (entry.path === '/v1/ping') {
        if (rejectNextPing) return { ok: false, status: 401, async json() { return { error: 'Unauthorized' }; } };
        return { ok: true, status: 200, async json() { return { app: 'Stow', mediaEnabled: false }; } };
      }
      return { ok: true, status: 200, async json() { return { ok: true }; } };
    },
  });

  const pairRes = await h.sendRuntimeMessage({ type: 'pair', pairingCode: 'ABCD1234' });
  assert.equal(pairRes.ok, true);
  const pairReq = h.stowRequests.find(r => r.path === '/v1/pair');
  assert.equal(pairReq.body.browserName, 'Chrome', 'detectBrowserIdentity must ignore sourceAppOverride');
  assert.ok(pairReq.body.instanceID && pairReq.body.instanceID.length >= 8);
  assert.equal(pairReq.headers['X-Stow-Browser'], 'Chrome');
  assert.equal(pairReq.headers['X-Stow-Instance'], pairReq.body.instanceID);
  assert.equal(h.localStore.get('instanceID'), pairReq.body.instanceID);

  // Heartbeat alarm triggers ping with same stable instanceID
  assert.equal(h.createdAlarms.some(a => a.name === 'stow-heartbeat'), true);
  await h.alarmListeners[0]({ name: 'stow-heartbeat' });
  const pingReq = h.stowRequests.find(r => r.path === '/v1/ping');
  assert.equal(pingReq.headers['X-Stow-Browser'], 'Chrome');
  assert.equal(pingReq.headers['X-Stow-Instance'], pairReq.body.instanceID);

  // Revocation (401) clears stale authToken
  rejectNextPing = true;
  const revokedRes = await h.sendRuntimeMessage({ type: 'ping' });
  assert.equal(revokedRes.ok, false);
  assert.equal(revokedRes.code, 'unpaired');
  assert.equal(h.localStore.has('authToken'), false);
});

test('Manifest defines bare arrow icons and action default_icon for all browsers without background rectangle SVG', () => {
  const manifestPath = new URL('../manifest.json', import.meta.url);
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  const sizes = ['16', '32', '48', '128'];
  assert.deepEqual(Object.keys(manifest.icons), sizes);
  assert.deepEqual(Object.keys(manifest.action.default_icon), sizes);

  for (const size of sizes) {
    assert.equal(manifest.icons[size], `icons/${size}.png`);
    assert.equal(manifest.action.default_icon[size], `icons/${size}.png`);
    const pngPath = new URL(`../${manifest.icons[size]}`, import.meta.url);
    assert.equal(existsSync(pngPath), true, `Missing ${manifest.icons[size]}`);
    const bytes = readFileSync(pngPath);
    assert.deepEqual(Array.from(bytes.subarray(0, 4)), [0x89, 0x50, 0x4e, 0x47], `${manifest.icons[size]} must be a PNG`);
    assert.ok(statSync(pngPath).size > 100);
  }

  const arrowSvg = readFileSync(new URL('../icons/holen-arrow-amber.svg', import.meta.url), 'utf8');
  assert.equal(arrowSvg.includes('<rect'), false, 'Bare arrow SVG must not draw a surrounding rectangle');
  assert.equal(existsSync(new URL('../icons/holen-logo-amber.svg', import.meta.url)), false);
});

test('Search browser is detected as Search even when search-shim spoofs Chrome UA and userAgentData', async () => {
  const h = createExtensionHarness({
    searchShim: true,
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36',
    userAgentData: { brands: [{ brand: 'Chromium', version: '156' }, { brand: 'Google Chrome', version: '156' }] },
    extensionURL: 'chrome-extension://olpnlnlpgigifiifhfhncpdnndnpggkj/',
  });

  const pingRes = await h.sendRuntimeMessage({ type: 'ping' });
  assert.equal(pingRes.ok, true);
  const pingReq = h.stowRequests.find(r => r.path === '/v1/ping');
  assert.equal(pingReq.headers['X-Stow-Browser'], 'Search');

  const dlState = await h.triggerDownload({
    id: 701,
    url: 'https://example.com/archive.zip',
    filename: 'archive.zip',
  });
  assert.equal(dlState.state, 'erased');
  const dlReq = h.stowRequests.find(r => r.path === '/v1/download');
  assert.equal(dlReq.headers['X-Stow-Browser'], 'Search');
  assert.equal(dlReq.body.sourceApp, 'Search');
});

if (process.env.STOW_TEST_PORT) {
  test('Pair and capture via the live Swift server', async () => {
    const port = Number(process.env.STOW_TEST_PORT);
    const h = createExtensionHarness({
      initialStorage: {capture:true}, cookies: [],
      fetchHandler: (req, init) => fetch('http://127.0.0.1:' + port + req.path, {
        ...init, headers: {...init.headers, Origin: process.env.STOW_TEST_ORIGIN}
      })
    });
    const paired = await h.sendRuntimeMessage({type:'pair', pairingCode: readFileSync(0,'utf8').trim()});
    assert.equal(paired.ok, true, 'Pairing failed');
    const result = await h.triggerDownload({id:901, url:process.env.STOW_TEST_URL,
      mime:'application/octet-stream'}, {waitMs:3000});
    assert.equal(result.state, 'erased');
    assert.equal(h.stowRequests.filter(req => req.path === '/v1/download').length,1);
  });
}
