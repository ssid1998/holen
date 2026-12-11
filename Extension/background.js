const baseURL = 'http://127.0.0.1:47321';
const isHTTP = value => typeof value === 'string' && /^https?:\/\//i.test(value);

async function api(path, body) {
  let response;
  try {
    response = await fetch(baseURL + path, {
      method: body ? 'POST' : 'GET',
      headers: { 'X-MDM-Client': 'extension', ...(body && { 'Content-Type': 'application/json' }) },
      ...(body && { body: JSON.stringify(body) }),
      // Probing runs yt-dlp; /v1/download test-fetches the file (up to 10 s) before answering.
      signal: AbortSignal.timeout({ '/v1/media/probe': 24000, '/v1/download': 15000 }[path] ?? 3000),
    });
  } catch {
    throw { code: 'unreachable', message: "MDM isn't running" };
  }
  const data = await response.json();
  if (!response.ok) throw { code: 'api', message: data.error || 'MDM could not complete this request' };
  return data;
}

async function download({ url, referrer, fileName, mime }) {
  if (!isHTTP(url)) throw { code: 'invalid', message: 'This download URL is not supported' };
  const cookies = await chrome.cookies.getAll({ url });
  return api('/v1/download', {
    url, referrer, fileName, mime,
    cookies: cookies.map(cookie => `${cookie.name}=${cookie.value}`).join('; '),
    userAgent: navigator.userAgent,
  });
}

chrome.runtime.onInstalled.addListener(async () => {
  const { capture = true } = await chrome.storage.local.get('capture');
  await chrome.storage.local.set({ capture });
  await chrome.contextMenus.removeAll();
  chrome.contextMenus.create({ id: 'mdm-download', title: 'Download with MDM', contexts: ['link'], targetUrlPatterns: ['http://*/*', 'https://*/*'] });
});

chrome.runtime.onMessage.addListener((message, sender, respond) => {
  if (sender.id !== chrome.runtime.id) return;
  const actions = {
    ping: () => api('/v1/ping'),
    probe: async () => {
      const cookies = (await chrome.cookies.getAll({ url: message.pageURL }))
        .map(({ name, value, domain, path, secure, expirationDate }) => ({ name, value, domain, path, secure, expirationDate }));
      return api('/v1/media/probe', { pageURL: message.pageURL, cookies, referer: message.referer });
    },
    mediaDownload: () => api('/v1/media/download', { pageURL: message.pageURL, optionID: message.optionID, title: message.title }),
    download: () => download(message),
    open: () => chrome.tabs.create({ url: 'mdm://open' }),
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
// at this point means that box never appears. If MDM declines, suggest() lets the browser carry on.
chrome.downloads.onDeterminingFilename.addListener((item, suggest) => {
  handOff(item).then(taken => {
    if (!taken) return suggest();
    chrome.downloads.cancel(item.id).then(() => chrome.downloads.erase({ id: item.id }));
  });
  return true;
});

async function handOff(item) {
  const url = item.finalUrl || item.url;
  if (!isHTTP(url)) return false;
  const { capture = true } = await chrome.storage.local.get('capture');
  if (!capture) return false;
  try {
    await api('/v1/ping');
    const fileName = item.filename.split(/[\\/]/).pop() || new URL(url).pathname.split('/').pop();
    await download({ url, referrer: item.referrer, fileName, mime: item.mime });
    return true;
  } catch (error) {
    console.info('MDM left the browser download in place:', error.message);
    return false;
  }
}

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  if (info.menuItemId !== 'mdm-download') return;
  try {
    await download({ url: info.linkUrl, referrer: info.pageUrl || tab?.url });
  } catch (error) {
    console.warn('MDM could not receive this link:', error.message);
    await chrome.action.openPopup();
  }
});

// Media sniffing, like IDM: remember the video files and stream playlists each tab actually loads,
// so pages yt-dlp doesn't understand can still be downloaded. Kept in session storage because
// the service worker can be stopped between events.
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

chrome.webRequest.onHeadersReceived.addListener(details => {
  if (details.tabId < 0 || details.statusCode >= 400) return;
  const kind = classify(details.url, header(details.responseHeaders, 'content-type'), details.type);
  if (!kind) return;
  const range = header(details.responseHeaders, 'content-range')?.split('/')[1];
  const size = Number(range || header(details.responseHeaders, 'content-length')) || null;
  const key = sniffKey(details.tabId);
  // Requests land in bursts; chaining the read-modify-write keeps one from overwriting another.
  sniffWrites = sniffWrites.then(async () => {
    const list = ((await chrome.storage.session.get(key))[key] || []).filter(item => item.url !== details.url);
    list.push({ url: details.url, kind, size: kind === 'file' ? size : null });
    await chrome.storage.session.set({ [key]: list.slice(-12) });
  }).catch(() => {});
}, { urls: ['http://*/*', 'https://*/*'], types: ['media', 'xmlhttprequest', 'other'] }, ['responseHeaders']);

chrome.tabs.onUpdated.addListener((tabId, change) => {
  if (change.url) chrome.storage.session.remove(sniffKey(tabId));
});
chrome.tabs.onRemoved.addListener(tabId => chrome.storage.session.remove(sniffKey(tabId)));

async function sniffedFor(tabId) {
  if (tabId == null) return [];
  const key = sniffKey(tabId);
  return (await chrome.storage.session.get(key))[key] || [];
}
