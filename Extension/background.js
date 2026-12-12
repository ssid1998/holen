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
        'X-Stow-Client': 'extension',
        'X-Stow-Browser': browserName,
        'X-Stow-Instance': instanceID,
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

async function ping() {
  const data = await api('/v1/ping');
  await chrome.storage.local.set({ mediaEnabled: Boolean(data.mediaEnabled) });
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

const HEARTBEAT_ALARM = 'stow-heartbeat';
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

chrome.runtime.onInstalled.addListener(async () => {
  const { capture = true, mediaEnabled = false, sourceAppOverride = 'Auto' } =
    await chrome.storage.local.get(['capture', 'mediaEnabled', 'sourceAppOverride']);
  await chrome.storage.local.set({ capture, mediaEnabled: Boolean(mediaEnabled), sourceAppOverride });
  await getInstanceID();
  scheduleHeartbeat();
  sendHeartbeat();
  if (chrome.contextMenus?.removeAll && chrome.contextMenus?.create) {
    await chrome.contextMenus.removeAll().catch(() => {});
    chrome.contextMenus.create({
      id: 'stow-download',
      title: 'Download with Holen',
      contexts: ['link'],
      targetUrlPatterns: ['http://*/*', 'https://*/*'],
    });
  }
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
    captureClick: async () => {
      if (!isHTTP(message.url)) return { taken: false };
      const { capture = true, authToken = '' } = await chrome.storage.local.get(['capture', 'authToken']);
      if (!capture || !authToken) return { taken: false };
      await ping();
      await download({
        url: message.url,
        referrer: message.referrer,
        fileName: message.fileName,
      });
      return { taken: true };
    },
    open: () => chrome.tabs.create({ url: 'stow://open' }),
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
  if (info.menuItemId !== 'stow-download') return;
  try {
    await download({ url: info.linkUrl, referrer: info.pageUrl || tab?.url });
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
