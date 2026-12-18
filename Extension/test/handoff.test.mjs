import assert from 'node:assert/strict';
import { existsSync, readFileSync, statSync } from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const BACKGROUND_PATH = process.env.HOLEN_BACKGROUND || new URL('../background.js', import.meta.url).pathname;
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
  contextRemoveAllSync = false,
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

  const contextMenuCreates = [];
  const contextMenuCallbacks = [];
  const holenRequests = [];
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
      removeAll: contextRemoveAllSync ? () => undefined : async () => {},
      create(props, callback) { contextMenuCreates.push(props); if (callback) contextMenuCallbacks.push(callback); },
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
    holenRequests.push(entry);

    if (fetchHandler) {
      return fetchHandler(entry, init);
    }
    if (parsed.pathname === '/v1/ping') {
      return { ok: true, status: 200, async json() { return { app: 'Holen', mediaEnabled: true }; } };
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
    contextMenuCreates,
    contextMenuCallbacks,
    holenRequests,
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

  const downloads = h.holenRequests.filter(r => r.path === '/v1/download');
  assert.equal(downloads.length, 1, 'Exactly one /v1/download request expected');
  assert.equal(downloads[0].headers['X-Holen-Client'], 'extension');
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
          return { ok: true, status: 200, async json() { return { app: 'Holen', mediaEnabled: false }; } };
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
  // 1. Network error (Holen not running)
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
  assert.equal(hUnpaired.holenRequests.length, 0, 'Should not hit network when authToken is empty');
});

test('Capture disabled and non-HTTP URLs bypass Holen and call suggest()', async () => {
  const hDisabled = createExtensionHarness({
    initialStorage: { capture: false, authToken: 'test-token' },
  });
  const s1 = await hDisabled.triggerDownload({
    id: 401,
    url: 'https://example.com/doc.pdf',
    filename: 'doc.pdf',
  });
  assert.equal(s1.suggestCalls, 1);
  assert.equal(hDisabled.holenRequests.length, 0);

  const hBlob = createExtensionHarness();
  const s2 = await hBlob.triggerDownload({
    id: 402,
    url: 'blob:https://example.com/1234-5678',
    filename: 'export.csv',
  });
  assert.equal(s2.suggestCalls, 1);
  assert.equal(hBlob.holenRequests.length, 0);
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

  const dlCalls = h.holenRequests.filter(r => r.path === '/v1/download');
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

  assert.equal(h.holenRequests.filter(r => r.path === '/v1/download').length, 1, 'Expected handoff using URL filename fallback');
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
    { menuItemId: 'holen-download', linkUrl: 'https://example.com/ctx.tar.gz', pageUrl: 'https://example.com/' },
    { url: 'https://example.com/' },
  );
  assert.equal(h.holenRequests.filter(r => r.path === '/v1/download').length, 1);
  assert.equal(h.openPopupCalls.length, 0);

  // Context menu click when Holen is offline opens popup
  const hOffline = createExtensionHarness({
    fetchHandler: async () => { throw new TypeError('ECONNREFUSED'); },
  });
  await hOffline.listeners.contextMenuClicked[0](
    { menuItemId: 'holen-download', linkUrl: 'https://example.com/ctx-offline.tar.gz', pageUrl: 'https://example.com/' },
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
  const uaReq = hUA.holenRequests.find(r => r.path === '/v1/download');
  assert.equal(uaReq.body.sourceApp, 'Search');

  const hOverride = createExtensionHarness({
    initialStorage: { capture: true, authToken: 'test-token', sourceAppOverride: 'Search' },
  });
  await hOverride.triggerDownload({ id: 1005, url: 'https://example.com/search2.pdf', filename: 'search2.pdf' });
  const overrideReq = hOverride.holenRequests.find(r => r.path === '/v1/download');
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
  const clickReq = hWebKitSearch.holenRequests.find(r => r.path === '/v1/download');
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

  // 5. JS widget with data-download-url but no anchor: captured when the URL is a file
  const widgetHarness = runContentHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15',
    sendMessage: async msg => (msg.type === 'captureClick' ? { ok: true, data: { taken: true } } : { ok: true, data: { mediaEnabled: false } }),
  });
  await new Promise(r => setTimeout(r, 10));
  const widget = {
    closest: () => null,
    getAttribute: name => (name === 'data-download-url' ? 'https://cdn.example.com/vendor/app-arm64.dmg' : null),
  };
  const evWidget = { button: 0, defaultPrevented: false, target: widget, composedPath: () => [widget], preventDefault() { this.defaultPrevented = true; } };
  for (const fn of (widgetHarness.docListeners.get('click') || [])) fn(evWidget);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(evWidget.defaultPrevented, true, 'data-URL widget file click prevented');
  assert.equal(widgetHarness.sentMessages.some(m => m.type === 'captureClick' && m.url === 'https://cdn.example.com/vendor/app-arm64.dmg' && m.fileName === 'app-arm64.dmg'), true);

  // 6. Widget carrying a page URL in data-url: left completely alone
  const pageWidget = {
    closest: () => null,
    getAttribute: name => (name === 'data-url' ? 'https://example.com/pricing' : null),
  };
  const evPage = { button: 0, defaultPrevented: false, target: pageWidget, composedPath: () => [pageWidget], preventDefault() { this.defaultPrevented = true; } };
  for (const fn of (widgetHarness.docListeners.get('click') || [])) fn(evPage);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(evPage.defaultPrevented, false, 'non-file data URL never hijacked');
});

test('captureProbe takes only Content-Disposition attachments and leaves inline files with the browser', async () => {
  const probeHandler = disposition => async entry => {
    if (entry.path === '/v1/ping') {
      return { ok: true, status: 200, async json() { return { app: 'Holen', mediaEnabled: false }; } };
    }
    if (entry.path === '/v1/download') {
      return { ok: true, status: 200, async json() { return { ok: true }; } };
    }
    return {
      ok: true,
      status: 206,
      headers: { get: name => (name.toLowerCase() === 'content-disposition' ? disposition : null) },
      body: { async cancel() {} },
      async json() { return {}; },
    };
  };
  const webKitSearch = {
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15',
    extensionURL: 'chrome-extension://kkjpbbkiglbaioiocoocaffebdionlpm/',
  };

  // Attachment: probed, then handed to Holen like a captureClick download.
  const hAttach = createExtensionHarness({
    ...webKitSearch,
    fetchHandler: probeHandler('attachment; filename="report.pdf"'),
  });
  const attachRes = await hAttach.sendRuntimeMessage({
    type: 'captureProbe',
    url: 'https://example.com/files/report.pdf',
    referrer: 'https://example.com/files/',
    fileName: 'report.pdf',
  });
  assert.equal(attachRes.ok, true);
  assert.equal(attachRes.data.taken, true);
  const attachReq = hAttach.holenRequests.find(r => r.path === '/v1/download');
  assert.equal(attachReq.body.url, 'https://example.com/files/report.pdf');
  assert.equal(attachReq.body.fileName, 'report.pdf');
  assert.equal(attachReq.body.sourceApp, 'Search');
  assert.equal(hAttach.holenRequests.some(r => r.path === '/files/report.pdf'), true, 'disposition probe fetched the file URL');

  // Inline: browser keeps the download/view; Holen is never asked.
  const hInline = createExtensionHarness({
    ...webKitSearch,
    fetchHandler: probeHandler('inline; filename="report.pdf"'),
  });
  const inlineRes = await hInline.sendRuntimeMessage({
    type: 'captureProbe',
    url: 'https://example.com/files/report.pdf',
    referrer: 'https://example.com/files/',
    fileName: 'report.pdf',
  });
  assert.equal(inlineRes.ok, true);
  assert.equal(inlineRes.data.taken, false);
  assert.equal(hInline.holenRequests.some(r => r.path === '/v1/download'), false);

  // Probe failure (network error): fall back to the browser, never block it.
  const hProbeFail = createExtensionHarness({
    ...webKitSearch,
    fetchHandler: async entry => {
      if (entry.path === '/v1/ping') {
        return { ok: true, status: 200, async json() { return { app: 'Holen', mediaEnabled: false }; } };
      }
      throw new Error('network down');
    },
  });
  const failRes = await hProbeFail.sendRuntimeMessage({
    type: 'captureProbe',
    url: 'https://example.com/files/report.pdf',
    referrer: 'https://example.com/files/',
    fileName: 'report.pdf',
  });
  assert.equal(failRes.ok, true);
  assert.equal(failRes.data.taken, false);
  assert.equal(hProbeFail.holenRequests.some(r => r.path === '/v1/download'), false);
});

test('content.js probes ambiguous file links in Search and replays inline clicks', async () => {
  const safariUA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15';
  function runProbeContentHarness(sendMessage) {
    const docListeners = new Map();
    const sentMessages = [];
    const fallbackClicks = [];
    const documentElement = {};
    const anchor = {
      href: 'https://example.com/files/report.pdf',
      isConnected: true,
      hasAttribute: () => false,
      getAttribute: () => null,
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
      location: { href: 'https://example.com/files/', assign() {} },
      navigator: { userAgent: safariUA },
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
  async function clickAnchor(harness) {
    await new Promise(r => setTimeout(r, 10));
    const ev = { button: 0, defaultPrevented: false, target: harness.anchor, preventDefault() { this.defaultPrevented = true; } };
    for (const fn of (harness.docListeners.get('click') || [])) fn(ev);
    await new Promise(r => setTimeout(r, 10));
    return ev;
  }

  // PDF link (no download hint): probed, taken by Holen, click not replayed.
  const takenProbe = runProbeContentHarness(async msg =>
    (msg.type === 'captureProbe' ? { ok: true, data: { taken: true } } : { ok: true, data: { mediaEnabled: false } }));
  const evTaken = await clickAnchor(takenProbe);
  assert.equal(evTaken.defaultPrevented, true);
  assert.equal(takenProbe.sentMessages.some(m => m.type === 'captureProbe' && m.fileName === 'report.pdf'), true);
  assert.equal(takenProbe.sentMessages.some(m => m.type === 'captureClick'), false);
  assert.equal(takenProbe.fallbackClicks.length, 0);

  // Inline verdict: click replayed so the browser can view the file.
  const inlineProbe = runProbeContentHarness(async msg =>
    (msg.type === 'captureProbe' ? { ok: true, data: { taken: false } } : { ok: true, data: { mediaEnabled: false } }));
  const evInline = await clickAnchor(inlineProbe);
  assert.equal(evInline.defaultPrevented, true);
  assert.equal(inlineProbe.fallbackClicks.length, 1);

  // Ordinary page link: never probed, never prevented.
  const pageHarness = runProbeContentHarness(async () => ({ ok: true, data: { taken: true } }));
  pageHarness.anchor.href = 'https://example.com/about/team';
  const evPage = await clickAnchor(pageHarness);
  assert.equal(evPage.defaultPrevented, false);
  assert.equal(pageHarness.sentMessages.some(m => m.type === 'captureProbe'), false);
  assert.equal(pageHarness.fallbackClicks.length, 0);
});

test('content.js shows a Holen context menu for download links and images in Search (WebKit)', async () => {
  class FakeElement {
    constructor(tag = 'div') {
      this.tagName = String(tag).toUpperCase();
      this.style = { setProperty() {} };
      this.dataset = {};
      this.children = [];
      this._attrs = {};
      this._listeners = {};
      const classes = new Set();
      this.classList = {
        add: c => classes.add(c),
        remove: c => classes.delete(c),
        toggle: (c, force) => (force ? classes.add(c) : classes.delete(c)),
        contains: c => classes.has(c),
      };
    }
    setAttribute(k, v) { this._attrs[k] = String(v); }
    getAttribute(k) { return k in this._attrs ? this._attrs[k] : null; }
    appendChild(kid) { this.children.push(kid); kid.parentNode = this; return kid; }
    append(...kids) { kids.forEach(k => this.appendChild(k)); }
    remove() { this.removed = true; }
    addEventListener(type, fn) { (this._listeners[type] ||= []).push(fn); }
    attachShadow() { this.shadowRoot = new FakeElement('shadow-root'); return this.shadowRoot; }
    querySelectorAll() { return []; }
    closest() { return null; }
  }

  function runContextHarness({ userAgent, sendMessage, getComputedStyle, contextMenuReady = false }) {
    const docListeners = new Map();
    const sentMessages = [];
    const fallbackClicks = [];
    const openedUrls = [];
    const copiedTexts = [];
    const documentElement = new FakeElement('html');
    const body = new FakeElement('body');
    const anchor = {
      href: 'https://example.com/files/archive.zip',
      isConnected: true,
      hasAttribute: () => false,
      getAttribute: () => null,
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
    const image = {
      currentSrc: 'https://cdn.example.com/assets/photo%20cat.png?w=800',
      src: 'https://cdn.example.com/assets/photo%20cat.png?w=800',
      closest: sel => (sel === 'img' ? image : null),
    };
    Object.setPrototypeOf(image, Element.prototype);

    const context = vm.createContext({
      Element,
      getComputedStyle,
      URL,
      innerWidth: 1024,
      innerHeight: 768,
      location: { href: 'https://example.com/files/', assign() {} },
      navigator: {
        userAgent,
        clipboard: { writeText: async text => { copiedTexts.push(text); } },
      },
      window: { open: url => openedUrls.push(url) },
      document: {
        documentElement,
        body,
        createElement: tag => new FakeElement(tag),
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
          local: { get: async () => ({ mediaEnabled: false, capture: true, authToken: 'tok', contextMenuReady }) },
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
    return { docListeners, sentMessages, fallbackClicks, openedUrls, copiedTexts, anchor, image, documentElement };
  }

  function contextMenuEvent(target, path) {
    return {
      target,
      clientX: 40,
      clientY: 60,
      defaultPrevented: false,
      stopped: false,
      preventDefault() { this.defaultPrevented = true; },
      stopPropagation() { this.stopped = true; },
      composedPath() { return path || [target]; },
    };
  }
  function fireContextMenu(harness, target, path) {
    const ev = contextMenuEvent(target, path);
    for (const fn of (harness.docListeners.get('contextmenu') || [])) fn(ev);
    return ev;
  }
  function menuButtons(harness) {
    const host = harness.documentElement.children[harness.documentElement.children.length - 1];
    const menu = host.shadowRoot.children.find(c => c._attrs.role === 'menu');
    return menu.children.filter(c => c.tagName === 'BUTTON');
  }
  function clickButton(button) {
    for (const fn of (button._listeners.click || [])) fn({});
  }

  const safariUA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15';
  const harness = runContextHarness({
    userAgent: safariUA,
    sendMessage: async msg => (msg.type === 'captureClick' ? { ok: true, data: { taken: true } } : { ok: true, data: { mediaEnabled: false } }),
  });
  await new Promise(r => setTimeout(r, 10));

  // Download link: native menu replaced, first item sends the file to Holen.
  const evLink = fireContextMenu(harness, harness.anchor);
  assert.equal(evLink.defaultPrevented, true);
  let buttons = menuButtons(harness);
  assert.deepEqual(buttons.map(b => b.textContent), ['Download with Holen', 'Save with Browser…', 'Open Link in New Tab', 'Copy Link Address']);
  clickButton(buttons[0]);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(harness.sentMessages.some(m => m.type === 'captureClick' && m.url === 'https://example.com/files/archive.zip' && m.fileName === 'archive.zip'), true);
  assert.equal(harness.fallbackClicks.length, 0);

  // "Save with Browser…" replays the native anchor download.
  fireContextMenu(harness, harness.anchor);
  buttons = menuButtons(harness);
  clickButton(buttons[1]);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(harness.fallbackClicks.length, 1);

  // Image: Holen item downloads the image itself.
  const evImg = fireContextMenu(harness, harness.image);
  assert.equal(evImg.defaultPrevented, true);
  buttons = menuButtons(harness);
  assert.deepEqual(buttons.map(b => b.textContent), ['Download with Holen', 'Save with Browser…', 'Open Image in New Window', 'Copy Image Address']);
  clickButton(buttons[0]);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(harness.sentMessages.some(m => m.type === 'captureClick' && m.url === 'https://cdn.example.com/assets/photo%20cat.png?w=800' && m.fileName === 'photo cat.png'), true);

  // Shadow-root image: event.target is retargeted to the host, so
  // closest('img') from the target misses; the composed path still
  // carries the real <img> and the Holen menu must win.
  const shadowImg = { tagName: 'IMG', currentSrc: 'https://cdn.example.com/shadow/deep.png', src: 'https://cdn.example.com/shadow/deep.png' };
  const shadowHost = { tagName: 'DIV', closest: () => null };
  const evShadow = fireContextMenu(harness, shadowHost, [shadowImg, shadowHost]);
  assert.equal(evShadow.defaultPrevented, true);
  buttons = menuButtons(harness);
  assert.deepEqual(buttons.map(b => b.textContent), ['Download with Holen', 'Save with Browser…', 'Open Image in New Window', 'Copy Image Address']);
  clickButton(buttons[0]);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(harness.sentMessages.some(m => m.type === 'captureClick' && m.url === 'https://cdn.example.com/shadow/deep.png' && m.fileName === 'deep.png'), true);

  // SVG <image>: no <img> element at all; the address lives on the SVG element.
  const svgImage = {
    tagName: 'image',
    href: { baseVal: '' },
    getAttribute: name => (name === 'href' ? 'https://cdn.example.com/vector/icon.svg' : null),
    closest: sel => (sel === 'image' ? svgImage : null),
  };
  const evSvg = fireContextMenu(harness, svgImage, [svgImage]);
  assert.equal(evSvg.defaultPrevented, true);
  buttons = menuButtons(harness);
  assert.deepEqual(buttons.map(b => b.textContent), ['Download with Holen', 'Save with Browser…', 'Open Image in New Window', 'Copy Image Address']);
  clickButton(buttons[0]);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(harness.sentMessages.some(m => m.type === 'captureClick' && m.url === 'https://cdn.example.com/vector/icon.svg' && m.fileName === 'icon.svg'), true);

  // Ordinary page link: native menu untouched.
  harness.anchor.href = 'https://example.com/about/team';
  const evPage = fireContextMenu(harness, harness.anchor);
  assert.equal(evPage.defaultPrevented, false);

  // CSS background image: no <img> and no link; the computed style
  // carries the picture URL Search's native menu would download.
  const bgHarness = runContextHarness({
    userAgent: safariUA,
    sendMessage: async msg => (msg.type === 'captureClick' ? { ok: true, data: { taken: true } } : { ok: true, data: { mediaEnabled: false } }),
    getComputedStyle: () => ({ backgroundImage: 'url("https://cdn.example.com/bg/hero.jpg")' }),
  });
  await new Promise(r => setTimeout(r, 10));
  const bgTarget = { tagName: 'DIV', closest: () => null };
  const evBg = fireContextMenu(bgHarness, bgTarget, [bgTarget]);
  assert.equal(evBg.defaultPrevented, true);
  const bgButtons = menuButtons(bgHarness);
  assert.deepEqual(bgButtons.map(b => b.textContent), ['Download with Holen', 'Save with Browser…', 'Open Image in New Window', 'Copy Image Address']);
  clickButton(bgButtons[0]);
  await new Promise(r => setTimeout(r, 10));
  assert.equal(bgHarness.sentMessages.some(m => m.type === 'captureClick' && m.url === 'https://cdn.example.com/bg/hero.jpg' && m.fileName === 'hero.jpg'), true);

  // Chrome UA: no page-level context menu takeover (downloads hook covers it).
  const chromeHarness = runContextHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/130.0.0.0 Safari/537.36',
    sendMessage: async () => ({ ok: true, data: { mediaEnabled: false } }),
  });
  await new Promise(r => setTimeout(r, 10));
  assert.equal(chromeHarness.docListeners.has('contextmenu'), false);

  // Native item registered: the browser's own menu (which now carries
  // "Download with Holen" from the background worker) is kept untouched
  // for both images and download links — no replacement menu.
  const nativeHarness = runContextHarness({
    userAgent: safariUA,
    contextMenuReady: true,
    sendMessage: async () => ({ ok: true, data: { mediaEnabled: false } }),
  });
  await new Promise(r => setTimeout(r, 10));
  const nativeChildren = nativeHarness.documentElement.children.length;
  const evNativeImg = fireContextMenu(nativeHarness, nativeHarness.image);
  assert.equal(evNativeImg.defaultPrevented, false, 'native menu kept for images when background item is registered');
  const evNativeLink = fireContextMenu(nativeHarness, nativeHarness.anchor);
  assert.equal(evNativeLink.defaultPrevented, false, 'native menu kept for download links when background item is registered');
  assert.equal(nativeHarness.documentElement.children.length, nativeChildren, 'no custom menu shown');
});

test('Safari/WebKit background loads cleanly when Chrome-only APIs are omitted and tags safari-web-extension:// as Safari', async () => {
  const hSafari = createExtensionHarness({
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15',
    extensionURL: 'safari-web-extension://com.siddhanth.holen.extension/',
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
  const req = hSafari.holenRequests.find(r => r.path === '/v1/download');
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
        return { ok: true, status: 200, async json() { return { app: 'Holen', mediaEnabled: false }; } };
      }
      return { ok: true, status: 200, async json() { return { ok: true }; } };
    },
  });

  const pairRes = await h.sendRuntimeMessage({ type: 'pair', pairingCode: 'ABCD1234' });
  assert.equal(pairRes.ok, true);
  const pairReq = h.holenRequests.find(r => r.path === '/v1/pair');
  assert.equal(pairReq.body.browserName, 'Chrome', 'detectBrowserIdentity must ignore sourceAppOverride');
  assert.ok(pairReq.body.instanceID && pairReq.body.instanceID.length >= 8);
  assert.equal(pairReq.headers['X-Holen-Browser'], 'Chrome');
  assert.equal(pairReq.headers['X-Holen-Instance'], pairReq.body.instanceID);
  assert.equal(h.localStore.get('instanceID'), pairReq.body.instanceID);

  // Heartbeat alarm triggers ping with same stable instanceID
  assert.equal(h.createdAlarms.some(a => a.name === 'holen-heartbeat'), true);
  await h.alarmListeners[0]({ name: 'holen-heartbeat' });
  const pingReq = h.holenRequests.find(r => r.path === '/v1/ping');
  assert.equal(pingReq.headers['X-Holen-Browser'], 'Chrome');
  assert.equal(pingReq.headers['X-Holen-Instance'], pairReq.body.instanceID);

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
  const pingReq = h.holenRequests.find(r => r.path === '/v1/ping');
  assert.equal(pingReq.headers['X-Holen-Browser'], 'Search');

  const dlState = await h.triggerDownload({
    id: 701,
    url: 'https://example.com/archive.zip',
    filename: 'archive.zip',
  });
  assert.equal(dlState.state, 'erased');
  const dlReq = h.holenRequests.find(r => r.path === '/v1/download');
  assert.equal(dlReq.headers['X-Holen-Browser'], 'Search');
  assert.equal(dlReq.body.sourceApp, 'Search');
});

test('Context menu items are created at startup (no onInstalled needed): separate link/image items in Chromium (C-06)', async () => {
  const h = createExtensionHarness();
  assert.equal(h.contextMenuCreates.length, 2, 'Chromium registers separate link and image items (combined item hid on images in Chrome 159)');
  assert.equal(h.contextMenuCallbacks.length, 2, 'create callbacks passed so duplicate-ID lastError is silenced on worker wake');
  await new Promise(r => setTimeout(r, 10));
  assert.equal(h.localStore.get('contextMenuReady'), true, 'content script told the native item is registered');
  const byId = Object.fromEntries(h.contextMenuCreates.map(item => [item.id, item]));
  assert.equal(byId['holen-download-file-link'].title, 'Download with Holen');
  assert.deepEqual(Array.from(byId['holen-download-file-link'].contexts), ['link']);
  assert.deepEqual(Array.from(byId['holen-download-file-link'].targetUrlPatterns), ['http://*/*', 'https://*/*']);
  assert.equal(byId['holen-download-file-image'].title, 'Download with Holen');
  assert.deepEqual(Array.from(byId['holen-download-file-image'].contexts), ['image']);
  assert.deepEqual(Array.from(byId['holen-download-file-image'].targetUrlPatterns), ['http://*/*', 'https://*/*']);
});

test('Search keeps the single combined context menu item (live-confirmed native menu path)', async () => {
  const h = createExtensionHarness({ searchShim: true });
  assert.equal(h.contextMenuCreates.length, 1, 'Search registers exactly one combined item');
  const item = h.contextMenuCreates[0];
  assert.equal(item.id, 'holen-download-file');
  assert.equal(item.title, 'Download with Holen');
  assert.deepEqual(Array.from(item.contexts), ['link', 'image']);
});

test('WebKit-style sync removeAll (returns undefined) does not abort menu creation on install', async () => {
  const h = createExtensionHarness({ contextRemoveAllSync: true });
  const before = h.contextMenuCreates.length;
  await h.listeners.onInstalled[0]();
  assert.equal(h.contextMenuCreates.length, before + 2, 'creation still attempted after sync removeAll (link + image items)');
});

test('Context menu image click downloads the image URL (srcUrl wins over linkUrl) with its file name', async () => {
  const h = createExtensionHarness();
  await h.listeners.contextMenuClicked[0](
    {
      menuItemId: 'holen-download-file-image',
      mediaType: 'image',
      srcUrl: 'https://example.com/assets/holen%20pic.png?width=800',
      linkUrl: 'https://example.com/gallery/page',
      pageUrl: 'https://example.com/gallery/',
    },
    { url: 'https://example.com/gallery/' },
  );
  const reqs = h.holenRequests.filter(r => r.path === '/v1/download');
  assert.equal(reqs.length, 1);
  assert.equal(reqs[0].body.url, 'https://example.com/assets/holen%20pic.png?width=800');
  assert.equal(reqs[0].body.fileName, 'holen pic.png');
  assert.equal(reqs[0].body.referrer, 'https://example.com/gallery/');

  // Plain link click (no mediaType): linkUrl is used, as before.
  const hLink = createExtensionHarness();
  await hLink.listeners.contextMenuClicked[0](
    { menuItemId: 'holen-download-file-link', linkUrl: 'https://example.com/files/report.pdf', pageUrl: 'https://example.com/' },
    { url: 'https://example.com/' },
  );
  const linkReq = hLink.holenRequests.find(r => r.path === '/v1/download');
  assert.equal(linkReq.body.url, 'https://example.com/files/report.pdf');
  assert.equal(linkReq.body.fileName, 'report.pdf');
});

test('video overlay button is Option A: flat dark tile, amber needle, auto-hide', () => {
  // Icon: bare amber needle (no nested squircle/circle), flat container is the tile.
  assert.match(contentSource, /class="needle" viewBox="0 0 160 144"/);
  assert.match(contentSource, /<path fill="#f59e0b" d="M79\.8618 0/);
  assert.equal(contentSource.includes('const arrow'), false);
  assert.equal(contentSource.includes('holenTileGradient'), false);
  // One flat 120x32 container, 8px radius, needle pinned in the right 32px slot.
  assert.match(contentSource, /\.action \{ position:relative;width:120px;height:32px/);
  assert.match(contentSource, /clip-path:inset\(0 0 0 88px round 8px\)/);
  assert.match(contentSource, /\.action\.expanded \.shell \{ background:#262626;clip-path:inset\(0 0 0 0 round 8px\)/);
  assert.match(contentSource, /<span class="label">Download<\/span><span class="divider"><\/span>/);
  // States: hidden by default, 50% on video hover, 100% expanded on tile hover/focus/menu.
  assert.match(contentSource, /\.action\.visible \{ opacity:\.5;/);
  assert.match(contentSource, /\.action\.expanded \{ opacity:1;/);
  assert.match(contentSource, /classList\.toggle\('expanded', menuOpen \|\| tileHovered \|\| tileFocused \|\| exitGraceTimer !== null\)/);
  // Auto-hide: fully gone 3s after the pointer stops over the video; 120ms exit grace on the tile.
  assert.match(contentSource, /idleHidden = true;/);
  assert.match(contentSource, /\}, 3000\);/);
  assert.match(contentSource, /exitGraceTimer = setTimeout\(\(\) => \{ exitGraceTimer = null; update\(\); \}, 120\)/);
});

if (process.env.HOLEN_TEST_PORT) {
  test('Pair and capture via the live Swift server', async () => {
    const port = Number(process.env.HOLEN_TEST_PORT);
    const h = createExtensionHarness({
      initialStorage: {capture:true}, cookies: [],
      fetchHandler: (req, init) => fetch('http://127.0.0.1:' + port + req.path, {
        ...init, headers: {...init.headers, Origin: process.env.HOLEN_TEST_ORIGIN}
      })
    });
    const paired = await h.sendRuntimeMessage({type:'pair', pairingCode: readFileSync(0,'utf8').trim()});
    assert.equal(paired.ok, true, 'Pairing failed');
    const result = await h.triggerDownload({id:901, url:process.env.HOLEN_TEST_URL,
      mime:'application/octet-stream'}, {waitMs:3000});
    assert.equal(result.state, 'erased');
    assert.equal(h.holenRequests.filter(req => req.path === '/v1/download').length,1);
  });
}
