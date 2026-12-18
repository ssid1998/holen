const baseURL = 'http://127.0.0.1:47832';
const isHTTP = value => typeof value === 'string' && /^https?:\/\//i.test(value);

async function getStoredAuth() {
  const { authToken = '', sourceAppOverride = 'Auto', mediaEnabled = false } =
    await chrome.storage.local.get(['authToken', 'sourceAppOverride', 'mediaEnabled']);
  return { authToken, sourceAppOverride, mediaEnabled: Boolean(mediaEnabled) };
}

async function detectBrowserIdentity() {
  // Search injects search-shim.js before background.js and spoofs a Chrome UA/userAgentData.
  if (globalThis.__searchShim || globalThis.__searchStorageGuard || globalThis.__searchKept) {
    return 'Search';
  }
  try {
    if (navigator.brave && typeof navigator.brave.isBrave === 'function' && await navigator.brave.isBrave()) {
      return 'Brave';
    }
  } catch {}
  const brands = Array.isArray(navigator.userAgentData?.brands)
    ? navigator.userAgentData.brands.map(b => b.brand || '').join(' ')
    : '';
  const ua = navigator.userAgent || '';
  const combined = `${brands} ${ua}`;
  if (/\bArc\b/i.test(combined)) return 'Arc';
  if (/\bDia\b/i.test(combined)) return 'Dia';
  if (/\bBrave\b/i.test(combined)) return 'Brave';
  if (/\bSearch\b/i.test(combined)) return 'Search';
  if (!/\bChrome\b/i.test(ua) && (/\bSafari\b/i.test(ua) || /\bAppleWebKit\b/i.test(ua))) {
    const extURL = typeof chrome?.runtime?.getURL === 'function' ? chrome.runtime.getURL('') : '';
    return extURL.startsWith('chrome-extension://') ? 'Search' : 'Safari';
  }
  return 'Chrome';
}

async function detectSourceApp() {
  const { sourceAppOverride } = await getStoredAuth();
  if (sourceAppOverride && sourceAppOverride !== 'Auto') {
    return sourceAppOverride;
  }
  return detectBrowserIdentity();
}

let instanceIDPromise = null;
async function getInstanceID() {
  if (!instanceIDPromise) {
    instanceIDPromise = (async () => {
      try {
        const { instanceID } = await chrome.storage.local.get('instanceID');
        if (typeof instanceID === 'string' && instanceID.trim()) return instanceID.trim();
      } catch {}
      const generated = typeof globalThis.crypto?.randomUUID === 'function'
        ? globalThis.crypto.randomUUID()
        : `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
      try {
        await chrome.storage.local.set({ instanceID: generated });
      } catch {}
      return generated;
    })();
  }
  return instanceIDPromise;
}

async function api(path, body, { requireAuth = true } = {}) {
  const { authToken } = await getStoredAuth();
  if (requireAuth && !authToken) {
    throw { code: 'unpaired', message: 'Pair extension with Holen' };
  }
  const [browserName, instanceID] = await Promise.all([detectBrowserIdentity(), getInstanceID()]);

  let response;
  try {
    response = await fetch(baseURL + path, {
      method: body ? 'POST' : 'GET',
      headers: {
        'X-Holen-Client': 'extension',
        'X-Holen-Browser': browserName,
        'X-Holen-Instance': instanceID,
        ...(authToken && { Authorization: `Bearer ${authToken}` }),
        ...(body && { 'Content-Type': 'application/json' }),
      },
      ...(body && { body: JSON.stringify(body) }),
      // Probing runs yt-dlp; /v1/download test-fetches the file (up to 10 s) before answering.
      signal: AbortSignal.timeout({ '/v1/media/probe': 24000, '/v1/download': 15000 }[path] ?? 3000),
    });
  } catch {
    throw { code: 'unreachable', message: "Holen isn't running" };
  }

  let data = {};
  try {
    data = await response.json();
  } catch {}

  if (response.status === 401) {
    if (authToken) {
      await chrome.storage.local.remove('authToken').catch(() => {});
    }
    throw { code: 'unpaired', message: data.error || 'Pair extension with Holen' };
  }
  if (!response.ok) {
    const isMediaDisabled = response.status === 403 && /media/i.test(data.error || '');
    throw {
      code: isMediaDisabled ? 'media_disabled' : 'api',
      message: data.error || 'Holen could not complete this request',
    };
  }
  return data;
}

let contextMenuPingRetryUsed = false;
async function ping() {
  const data = await api('/v1/ping');
  await chrome.storage.local.set({ mediaEnabled: Boolean(data.mediaEnabled) });
  // One forced context-menu creation retry once the bridge answers: by
  // then Search's shim relay to its native menu is certainly up, even if
  // the synchronous startup create raced it and was quietly dropped.
  if (!contextMenuPingRetryUsed) {
    contextMenuPingRetryUsed = true;
    createContextMenuItem(true);
  }
  return data;
}

async function pair(pairingCode) {
  const code = String(pairingCode || '').trim();
  if (!code) throw { code: 'invalid', message: 'Enter the pairing code shown in Holen' };
  const [browserName, instanceID] = await Promise.all([detectBrowserIdentity(), getInstanceID()]);
  const data = await api('/v1/pair', { pairingCode: code, browserName, instanceID }, { requireAuth: false });
  if (!data.token) throw { code: 'api', message: 'Pairing did not return a token' };
  await chrome.storage.local.set({
    authToken: data.token,
    mediaEnabled: Boolean(data.mediaEnabled),
  });
  scheduleHeartbeat();
  return data;
}

async function download({ url, referrer, fileName, mime, tag }) {
  if (!isHTTP(url)) throw { code: 'invalid', message: 'This download URL is not supported' };
  const cookies = await chrome.cookies.getAll({ url }).catch(() => []);
  const sourceApp = await detectSourceApp();
  return api('/v1/download', {
    url,
    referrer,
    fileName,
    mime,
    sourceApp,
    ...(tag && { tag }),
    cookies: cookies.map(cookie => `${cookie.name}=${cookie.value}`).join('; '),
    userAgent: navigator.userAgent,
  });
}

// WebKit browsers (Search/Safari) have no filename-determination hook for
// navigation downloads, so the content script probes ambiguous file links:
// only a real Content-Disposition: attachment means "download this".
async function probeAttachment(url) {
  try {
    const response = await fetch(url, {
      method: 'GET',
      headers: { Range: 'bytes=0-0' },
      credentials: 'include',
      redirect: 'follow',
      signal: typeof AbortSignal.timeout === 'function' ? AbortSignal.timeout(4000) : undefined,
    });
    const disposition = response.headers?.get?.('content-disposition') || '';
    try { await response.body?.cancel?.(); } catch {}
    return /attachment/i.test(disposition);
  } catch {
    return false;
  }
}

async function captureFromClick(message, { requireAttachment = false } = {}) {
  if (!isHTTP(message.url)) return { taken: false };
  const { capture = true, authToken = '' } = await chrome.storage.local.get(['capture', 'authToken']);
  if (!capture || !authToken) return { taken: false };
  if (requireAttachment && !await probeAttachment(message.url)) return { taken: false };
  await ping();
  await download({
    url: message.url,
    referrer: message.referrer,
    fileName: message.fileName,
  });
  return { taken: true };
}

const HEARTBEAT_ALARM = 'holen-heartbeat';
let lastHeartbeatAt = 0;

async function sendHeartbeat() {
  const now = Date.now();
  if (now - lastHeartbeatAt < 20_000) return;
  try {
    const { authToken = '' } = await chrome.storage.local.get('authToken');
    if (!authToken) return;
    lastHeartbeatAt = now;
    await ping();
  } catch {}
}

function scheduleHeartbeat() {
  try {
    chrome.alarms?.create?.(HEARTBEAT_ALARM, { periodInMinutes: 0.5 });
  } catch {}
}

chrome.alarms?.onAlarm?.addListener(alarm => {
  if (alarm?.name === HEARTBEAT_ALARM) return sendHeartbeat();
});

chrome.runtime.onStartup?.addListener(() => {
  scheduleHeartbeat();
  sendHeartbeat();
});

// "Download with Holen" in the page right-click menu. Chromium takes the
// native Download items over via onDeterminingFilename below, but WebKit
// browsers (Search/Safari) have no such hook for context-menu downloads, so
// this item is the only route from a right-click to Holen there. Create it
// synchronously at startup (WebKit may never fire onInstalled, and a worker
// can be suspended before an async chain reaches create) and tolerate both
// promise-style (Chrome) and sync-returning (WebKit) contextMenus APIs:
// removeAll() returning undefined must never abort creation.
const CONTEXT_MENU_IDS = new Set(['holen-download', 'holen-download-file', 'holen-download-file-link', 'holen-download-file-image']);
let contextMenuCreated = false;

// Chromium 159 quirk (live QA C-06): a single item with contexts
// ['link','image'] + targetUrlPatterns showed for links but never for
// images. Separate single-context items fix that in Chromium. Search's
// native menu handles the combined item correctly (live-confirmed), and
// separates would duplicate on linked images there, so Search/WebKit
// keeps the one combined registration.
function prefersCombinedContextMenu() {
  if (globalThis.__searchShim || globalThis.__searchStorageGuard || globalThis.__searchKept) return true;
  const ua = navigator.userAgent || '';
  return /AppleWebKit/i.test(ua) && !/Chrome|Chromium|CriOS|Edg|OPR|Arc|Dia|Brave/i.test(ua);
}

// Tell the content script whether the native "Download with Holen" item
// is registered, so WebKit/Search pages keep the browser's own menu
// (with our item inside it) instead of showing the replacement menu.
function markContextMenuReady() {
  contextMenuCreated = true;
  try { Promise.resolve(chrome.storage.local.set({ contextMenuReady: true })).catch(() => {}); } catch {}
}
function markContextMenuNotReady() {
  contextMenuCreated = false;
  try { Promise.resolve(chrome.storage.local.set({ contextMenuReady: false })).catch(() => {}); } catch {}
}

function createMenuItem(props, onDone) {
  try {
    const created = chrome.contextMenus.create(props, () => { void chrome.runtime.lastError; onDone(); });
    if (created === undefined) {
      // Sync-returning WebKit/Search-shim create: no promise to confirm
      // with, so count it done (the ping-time forced retry covers a
      // silently dropped relay).
      onDone();
    } else {
      Promise.resolve(created).then(
        () => onDone(),
        error => {
          if (/already exists|duplicate/i.test(String(error?.message || error))) onDone();
        },
      );
    }
  } catch {}
}

function createContextMenuItem(force = false) {
  if (contextMenuCreated && !force) return;
  const menus = chrome.contextMenus;
  if (!menus?.create) return;
  const patterns = ['http://*/*', 'https://*/*'];
  const results = [];
  const done = () => {
    results.push(true);
    if (results.length >= (prefersCombinedContextMenu() ? 1 : 2)) markContextMenuReady();
  };
  if (prefersCombinedContextMenu()) {
    createMenuItem({
      id: 'holen-download-file',
      title: 'Download with Holen',
      contexts: ['link', 'image'],
      targetUrlPatterns: patterns,
    }, done);
  } else {
    createMenuItem({
      id: 'holen-download-file-link',
      title: 'Download with Holen',
      contexts: ['link'],
      targetUrlPatterns: patterns,
    }, done);
    createMenuItem({
      id: 'holen-download-file-image',
      title: 'Download with Holen',
      contexts: ['image'],
      targetUrlPatterns: patterns,
    }, done);
  }
}

createContextMenuItem();

chrome.runtime.onInstalled.addListener(async () => {
  const { capture = true, mediaEnabled = false, sourceAppOverride = 'Auto' } =
    await chrome.storage.local.get(['capture', 'mediaEnabled', 'sourceAppOverride']);
  await chrome.storage.local.set({ capture, mediaEnabled: Boolean(mediaEnabled), sourceAppOverride });
  await getInstanceID();
  scheduleHeartbeat();
  sendHeartbeat();
  markContextMenuNotReady();
  try {
    await Promise.resolve(chrome.contextMenus?.removeAll?.()).catch(() => {});
  } catch {}
  createContextMenuItem(true);
});

scheduleHeartbeat();

chrome.runtime.onMessage.addListener((message, sender, respond) => {
  if (sender.id !== chrome.runtime.id) return;
  const actions = {
    ping: () => ping(),
    pair: () => pair(message.pairingCode),
    probe: async () => {
      const { mediaEnabled } = await getStoredAuth();
      if (!mediaEnabled) throw { code: 'media_disabled', message: 'Media downloads are disabled in Holen' };
      const cookies = (await chrome.cookies.getAll({ url: message.pageURL }).catch(() => []))
        .map(({ name, value, domain, path, secure, expirationDate }) => ({ name, value, domain, path, secure, expirationDate }));
      return api('/v1/media/probe', { pageURL: message.pageURL, cookies, referer: message.referer });
    },
    mediaDownload: async () => {
      const { mediaEnabled } = await getStoredAuth();
      if (!mediaEnabled) throw { code: 'media_disabled', message: 'Media downloads are disabled in Holen' };
      return api('/v1/media/download', { pageURL: message.pageURL, optionID: message.optionID, title: message.title });
    },
    download: () => download(message),
    captureClick: () => captureFromClick(message),
    captureProbe: () => captureFromClick(message, { requireAttachment: true }),
    open: () => chrome.tabs.create({ url: 'holen://open' }),
    sniffed: () => sniffedFor(sender.tab?.id),
  };
  if (!Object.hasOwn(actions, message.type)) return;
  Promise.resolve().then(actions[message.type]).then(
    data => respond({ ok: true, data }),
    error => respond({ ok: false, code: error.code || 'api', error: error.message || 'Request failed' }),
  );
  return true;
});

// The browser waits here for a file name before it shows its own "Save As" box, so taking the download
// at this point means that box never appears. If Holen declines, suggest() lets the browser carry on.
const pendingHandoffs = new Map();
chrome.downloads?.onDeterminingFilename?.addListener((item, suggest) => {
  let decision = pendingHandoffs.get(item.id);
  if (!decision) {
    decision = handOff(item).then(async taken => {
      if (!taken) return false;
      await chrome.downloads.cancel(item.id);
      // A history cleanup error must not restart a cancelled download.
      try { await chrome.downloads.erase({ id: item.id }); } catch { /* keep history */ }
      return true;
    }).catch(() => false).finally(() => pendingHandoffs.delete(item.id));
    pendingHandoffs.set(item.id, decision);
  }
  // Chrome requires every listener invocation to complete its filename decision,
  // including when the download was successfully cancelled after handoff.
  decision.then(() => suggest());
  return true;
});

async function handOff(item) {
  const url = item.finalUrl || item.url;
  if (!isHTTP(url)) return false;
  const { capture = true } = await chrome.storage.local.get('capture');
  if (!capture) return false;
  try {
    await ping();
    const fileName = (item.filename || '').split(/[\\/]/).pop() || new URL(url).pathname.split('/').pop();
    await download({ url, referrer: item.referrer, fileName, mime: item.mime });
    return true;
  } catch (error) {
    console.info('Holen left the browser download in place:', error.message);
    return false;
  }
}

chrome.contextMenus?.onClicked?.addListener(async (info, tab) => {
  if (!CONTEXT_MENU_IDS.has(info.menuItemId)) return;
  // A linked image carries both fields: the image itself is what Download
  // Image would save, so it wins over the surrounding link.
  const url = info.mediaType === 'image' && isHTTP(info.srcUrl) ? info.srcUrl : (info.linkUrl || info.srcUrl);
  if (!isHTTP(url)) return;
  let fileName;
  try {
    const raw = new URL(url).pathname.split('/').pop();
    fileName = raw ? decodeURIComponent(raw) : undefined;
  } catch {}
  try {
    await download({ url, referrer: info.pageUrl || tab?.url, fileName });
  } catch (error) {
    console.warn('Holen could not receive this link:', error.message);
    await chrome.action?.openPopup?.().catch(() => {});
  }
});

// Media sniffing: remember the video files and stream playlists each tab loads when Media is enabled.
const sniffKey = tabId => `sniff:${tabId}`;
let sniffWrites = Promise.resolve();

function classify(url, contentType, requestType) {
  const path = new URL(url).pathname.toLowerCase();
  const type = (contentType || '').toLowerCase();
  if (/\.m3u8$/.test(path) || type.includes('mpegurl')) return 'hls';
  if (/\.mpd$/.test(path) || type.includes('dash+xml')) return 'dash';
  if (/\.(ts|m4s|aac)$/.test(path) || /[?&](range|bytestart)=/.test(url)) return null;
  if (requestType === 'media' && (type.startsWith('video/') || /\.(mp4|webm|mov|m4v|mkv)$/.test(path))) return 'file';
  if (type.startsWith('video/') && /\.(mp4|webm|mov|m4v|mkv)$/.test(path)) return 'file';
  return null;
}

function header(headers, name) {
  return headers?.find(h => h.name.toLowerCase() === name)?.value;
}

if (chrome.webRequest?.onHeadersReceived && chrome.storage?.session) {
  chrome.webRequest.onHeadersReceived.addListener(details => {
    if (details.tabId < 0 || details.statusCode >= 400) return;
    const kind = classify(details.url, header(details.responseHeaders, 'content-type'), details.type);
    if (!kind) return;
    const range = header(details.responseHeaders, 'content-range')?.split('/')[1];
    const size = Number(range || header(details.responseHeaders, 'content-length')) || null;
    const key = sniffKey(details.tabId);
    sniffWrites = sniffWrites.then(async () => {
      const list = ((await chrome.storage.session.get(key))[key] || []).filter(item => item.url !== details.url);
      list.push({ url: details.url, kind, size: kind === 'file' ? size : null });
      await chrome.storage.session.set({ [key]: list.slice(-12) });
    }).catch(() => {});
  }, { urls: ['http://*/*', 'https://*/*'], types: ['media', 'xmlhttprequest', 'other'] }, ['responseHeaders']);
}

chrome.tabs?.onUpdated?.addListener((tabId, change) => {
  if (change.url) chrome.storage?.session?.remove(sniffKey(tabId)).catch(() => {});
});
chrome.tabs?.onRemoved?.addListener(tabId => chrome.storage?.session?.remove(sniffKey(tabId)).catch(() => {}));

async function sniffedFor(tabId) {
  if (tabId == null || !chrome.storage?.session) return [];
  const key = sniffKey(tabId);
  return (await chrome.storage.session.get(key))[key] || [];
}
