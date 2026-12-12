(() => {
  const overlays = new Map();
  const arrow = '<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><path d="M12 3v12m-5-5 5 5 5-5M5 16v5h14v-5"/></svg>';
  const send = message => chrome.runtime.sendMessage(message);
  const http = url => /^https?:\/\//i.test(url || '');
  const isWebKitBrowser = Boolean(globalThis.__searchShim || globalThis.__searchStorageGuard || globalThis.__searchKept) ||
    (!/\bChrome\b/i.test(navigator.userAgent || '') && (/\bSafari\b/i.test(navigator.userAgent || '') || /\bAppleWebKit\b/i.test(navigator.userAgent || '')));
  const downloadPathExt = /\.(dmg|pkg|zip|tar|gz|tgz|bz2|xz|zst|7z|rar|iso|img|exe|msi|deb|rpm|appimage|apk|ipa|whl|jar|vsix|safetensors|gguf|onnx|bin|pt|pth|ckpt|parquet|h5|hdf5|pkl|torrent|mp3|wav|flac|m4a|mp4|mov|mkv|webm|avi|epub|csv|xlsx|docx|pptx)$/i;
  let scheduled = false;
  let mediaEnabled = false;
  let captureReady = false;
  let bypassNextClick = false;
  const inFlightClicks = new Set();

  function isDownloadLink(link, parsedURL) {
    if (link.hasAttribute('download')) return true;
    const dl = (parsedURL.searchParams.get('download') || parsedURL.searchParams.get('dl') || '').toLowerCase();
    if (dl === '1' || dl === 'true') return true;
    const disp = (parsedURL.searchParams.get('response-content-disposition') || parsedURL.searchParams.get('content-disposition') || '').toLowerCase();
    if (disp.includes('attachment')) return true;
    return downloadPathExt.test(parsedURL.pathname);
  }

  function suggestedFileName(link, parsedURL) {
    const attr = link.getAttribute('download');
    if (attr && attr.trim()) return attr.trim();
    const raw = parsedURL.pathname.split('/').pop() || '';
    try {
      const decoded = decodeURIComponent(raw);
      return decoded || undefined;
    } catch {
      return raw || undefined;
    }
  }

  const probes = new Map();
  function probeFor(url) {
    if (!probes.has(url)) {
      const pending = send({ type: 'probe', pageURL: url }).then(result => {
        if (!result.ok) probes.delete(url);
        return result;
      }, error => {
        probes.delete(url);
        throw error;
      });
      probes.set(url, pending);
      setTimeout(() => probes.get(url) === pending && probes.delete(url), 10 * 60 * 1000);
    }
    return probes.get(url);
  }

  const postLinks = [
    [/(^|\.)(x|twitter)\.com$/, /^\/[^/]+\/status\/\d+/],
    [/(^|\.)instagram\.com$/, /^\/(p|reel|reels|tv)\/[\w-]+/],
    [/(^|\.)reddit\.com$/, /^\/r\/[^/]+\/comments\/\w+/],
    [/(^|\.)tiktok\.com$/, /^\/@[^/]+\/video\/\d+/],
    [/(^|\.)facebook\.com$/, /^\/([^/]+\/videos\/\d+|reel\/\d+|watch\/?\?v=\d+)/],
    [/(^|\.)youtube\.com$/, /^\/(watch\?v=[\w-]+|shorts\/[\w-]+)/],
  ];

  function canonical(url) {
    if (/(^|\.)youtube\.com$/.test(url.hostname)) {
      const id = url.pathname.startsWith('/shorts/') ? url.pathname.split('/')[2] : url.searchParams.get('v');
      if (id) return `https://www.youtube.com/watch?v=${encodeURIComponent(id)}`;
    }
    return url.href;
  }

  function pageURL(video) {
    const page = new URL(location.href);
    if (video?.closest('#movie_player, #shorts-player')) return canonical(page);
    const pattern = postLinks.find(([host]) => host.test(page.hostname))?.[1];
    if (pattern && video) {
      for (let node = video.parentElement, depth = 0; node && node !== document.body && depth < 25; node = node.parentElement, depth++) {
        for (const link of node.querySelectorAll('a[href]')) {
          const url = new URL(link.href, location.href);
          const match = url.hostname === page.hostname && (url.pathname + url.search).match(pattern);
          if (match) return canonical(new URL(match[0], url.origin));
        }
      }
    }
    return canonical(page);
  }

  function createOverlay(video) {
    const host = document.createElement('stow-video-download');
    host.style.cssText = 'all:initial!important;position:fixed!important;z-index:2147483647!important;pointer-events:none!important;';
    const root = host.attachShadow({ mode: 'closed' });
    root.innerHTML = `<style>
      :host { color-scheme:dark; } * { box-sizing:border-box; }
      button { font:500 12px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;color:#dadada;cursor:pointer;border:0; }
      .action { display:flex;gap:6px;align-items:center;padding:7px 10px;border-radius:8px;border:1px solid #363636;background:#1e1e1e;opacity:0;transition:opacity .14s;pointer-events:none; }
      .action.visible,.action:focus-visible { opacity:1;pointer-events:auto; }
      button:hover { background:#363636; }
      button:focus-visible { outline:2px solid #f59e0b;outline-offset:2px; }
      .menu { position:absolute;right:0;top:38px;width:284px;max-width:calc(100vw - 24px);max-height:60vh;overflow:auto;border:1px solid #363636;border-radius:10px;background:#1e1e1e;padding:4px;pointer-events:auto;font:12px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;color:#dadada; }
      [hidden] { display:none!important; }
      .title { padding:8px 10px;color:#bababa;font-weight:600;overflow-wrap:anywhere;border-bottom:1px solid #363636;margin-bottom:2px; }
      .row { width:100%;display:flex;align-items:center;justify-content:space-between;gap:12px;text-align:left;padding:8px 10px;border-radius:4px;background:transparent; }
      .detail { font-size:11px;color:#999999;white-space:nowrap;font-variant-numeric:tabular-nums; }
      .status { padding:10px;line-height:1.45;color:#bababa;overflow-wrap:anywhere; }
      .spinner { display:inline-block;width:11px;height:11px;margin-right:8px;border:2px solid #5a5a5a;border-top-color:#f59e0b;border-radius:50%;animation:spin .8s linear infinite; }
      @keyframes spin { to { transform:rotate(360deg); } }
    </style><button class="action" aria-label="Download this video" aria-haspopup="menu" aria-expanded="false">${arrow}Download</button><div class="menu" role="menu" hidden></div>`;
    const actionBtn = root.querySelector('.action');
    const menu = root.querySelector('.menu');
    let generation = 0;
    let hovered = false;
    let snapshot;

    function close() {
      generation++;
      menu.hidden = true;
      actionBtn.setAttribute('aria-expanded', 'false');
      update();
    }
    function status(text, spinner = false) {
      menu.replaceChildren();
      const element = document.createElement('div');
      element.className = 'status';
      if (spinner) {
        const icon = document.createElement('span');
        icon.className = 'spinner';
        element.append(icon);
      }
      element.append(document.createTextNode(text));
      menu.append(element);
    }
    function row(label, detail, action) {
      const button = document.createElement('button');
      button.className = 'row';
      button.setAttribute('role', 'menuitem');
      const name = document.createElement('span');
      name.textContent = label;
      const info = document.createElement('span');
      info.className = 'detail';
      info.textContent = detail || '';
      button.append(name, info);
      button.addEventListener('click', action);
      menu.append(button);
      return button;
    }
    async function handoff(message, token) {
      status('Sending to Holen…', true);
      try {
        const result = await send(message);
        if (generation !== token) return;
        if (!result.ok) { status(result.error); return; }
        close();
      } catch {
        if (generation === token) status('Reload this page to reconnect to Holen');
      }
    }
    async function showSniffed(error, token) {
      const found = await send({ type: 'sniffed' }).catch(() => null);
      if (token !== generation) return;
      const streams = found?.ok ? found.data : [];
      const files = streams.filter(item => item.kind === 'file');
      if (http(snapshot.source) && !files.some(item => item.url === snapshot.source)) files.push({ url: snapshot.source, size: null });
      const playlists = streams.filter(item => item.kind !== 'file').slice(0, 2);
      const sections = [];
      for (const playlist of playlists) {
        const result = await send({ type: 'probe', pageURL: playlist.url, referer: snapshot.referrer }).catch(() => null);
        if (token !== generation) return;
        if (result?.ok && result.data.options?.length) { sections.push({ playlist, options: result.data.options }); break; }
      }
      if (!sections.length && !files.length) {
        status(error || 'No downloadable video found on this page');
        return;
      }
      menu.replaceChildren();
      const title = document.createElement('div');
      title.className = 'title';
      title.textContent = document.title || 'Video on this page';
      menu.append(title);
      for (const { playlist, options } of sections) {
        for (const option of options) {
          row(`${option.label} · stream`, option.detail, () => handoff({ type: 'mediaDownload', pageURL: playlist.url, optionID: option.id, title: document.title }, token));
        }
      }
      for (const file of files.slice(-3).reverse()) {
        const name = decodeURIComponent(new URL(file.url).pathname.split('/').pop() || 'video');
        const size = file.size ? `${(file.size / 1048576).toFixed(1)} MB` : '';
        row(`Video file · ${name.slice(0, 32)}`, size, () => handoff({ type: 'download', url: file.url, referrer: snapshot.referrer }, token));
      }
    }

    async function probe(token) {
      status('Finding qualities…', true);
      try {
        const result = await probeFor(snapshot.pageURL);
        if (token !== generation) return;
        if (result.ok && Array.isArray(result.data.options) && result.data.options.length) {
          menu.replaceChildren();
          const title = document.createElement('div');
          title.className = 'title';
          title.textContent = result.data.title || 'Download video';
          menu.append(title);
          for (const option of result.data.options) {
            row(option.label, option.detail, () => handoff({ type: 'mediaDownload', pageURL: snapshot.pageURL, optionID: option.id }, token));
          }
        } else if (result.code === 'media_disabled') {
          mediaEnabled = false;
          close();
        } else if (result.code === 'unpaired') {
          status('Pair this extension in the Holen toolbar popup first.');
        } else if (result.code === 'unreachable') {
          status("Holen isn't running");
          row('Open Holen', '', async () => {
            const opening = await send({ type: 'open' });
            if (token !== generation) return;
            if (!opening.ok) { status(opening.error); return; }
            status('Waiting for Holen…', true);
            for (let attempt = 0; attempt < 6 && token === generation; attempt++) {
              await new Promise(resolve => setTimeout(resolve, 1000));
              if (token !== generation) return;
              const ping = await send({ type: 'ping' });
              if (ping.ok) { await probe(token); return; }
            }
            if (token === generation) status("Holen isn't running. Open Holen and try again.");
          });
        } else {
          await showSniffed(result.error, token);
        }
      } catch {
        if (generation === token) status('Reload this page to reconnect to Holen');
      }
      update();
    }
    actionBtn.addEventListener('click', () => {
      if (!menu.hidden) { close(); return; }
      for (const overlay of overlays.values()) overlay.close();
      snapshot = { pageURL: pageURL(video), referrer: location.href, source: video.currentSrc };
      menu.hidden = false;
      actionBtn.setAttribute('aria-expanded', 'true');
      probe(++generation);
      update();
    });
    function track(x, y) {
      if (!mediaEnabled) return;
      const rect = video.getBoundingClientRect();
      const inside = x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;
      if (inside === hovered) return;
      hovered = inside;
      update();
      if (inside && rect.width >= 240 && rect.height >= 135) probeFor(pageURL(video)).catch(() => {});
    }
    const resize = new ResizeObserver(schedule);
    resize.observe(video);

    function update() {
      if (!mediaEnabled) {
        host.style.setProperty('display', 'none', 'important');
        actionBtn.classList.remove('visible');
        actionBtn.tabIndex = -1;
        return;
      }
      const rect = video.getBoundingClientRect();
      const style = getComputedStyle(video);
      const visible = rect.width >= 240 && rect.height >= 135 && rect.bottom > 0 && rect.top < innerHeight && rect.right > 0 && rect.left < innerWidth && style.visibility === 'visible' && style.display !== 'none';
      const fullscreen = document.fullscreenElement;
      const parent = fullscreen && fullscreen.contains(video) ? fullscreen : document.documentElement;
      if (host.parentNode !== parent) parent.append(host);
      host.style.setProperty('display', visible ? 'block' : 'none', 'important');
      host.style.setProperty('top', `${Math.max(8, rect.top + 12)}px`, 'important');
      host.style.setProperty('left', `${Math.max(8, Math.min(innerWidth - 116, rect.right - 116))}px`, 'important');
      actionBtn.classList.toggle('visible', hovered || !menu.hidden);
      actionBtn.tabIndex = visible ? 0 : -1;
    }
    update();
    return { host, close, update, track, destroy() {
      close();
      resize.disconnect();
      host.remove();
    } };
  }

  function scan() {
    scheduled = false;
    if (!mediaEnabled) {
      for (const [video, overlay] of overlays) {
        overlay.destroy();
        overlays.delete(video);
      }
      return;
    }
    for (const [video, overlay] of overlays) {
      if (!video.isConnected) { overlay.destroy(); overlays.delete(video); }
      else overlay.update();
    }
    for (const video of document.querySelectorAll('video')) {
      if (!overlays.has(video)) overlays.set(video, createOverlay(video));
    }
  }
  function schedule() {
    if (!scheduled) { scheduled = true; requestAnimationFrame(scan); }
  }
  document.addEventListener('pointerdown', event => {
    for (const overlay of overlays.values()) if (!event.composedPath().includes(overlay.host)) overlay.close();
  }, true);
  function replayClick(link, parsedURL) {
    bypassNextClick = true;
    try {
      if (link.isConnected) link.click();
      else location.assign(parsedURL.href);
    } finally {
      bypassNextClick = false;
    }
  }

  if (isWebKitBrowser) {
    document.addEventListener('click', event => {
      if (bypassNextClick) {
        bypassNextClick = false;
        return;
      }
      if (!captureReady || event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) {
        return;
      }
      const target = event.target instanceof Element ? event.target : event.target?.parentElement;
      const link = target?.closest?.('a[href]');
      if (!link) return;
      let parsedURL;
      try {
        parsedURL = new URL(link.href, location.href);
      } catch {
        return;
      }
      if (!http(parsedURL.href) || !isDownloadLink(link, parsedURL)) return;
      event.preventDefault();
      if (inFlightClicks.has(parsedURL.href)) return;
      inFlightClicks.add(parsedURL.href);
      send({
        type: 'captureClick',
        url: parsedURL.href,
        referrer: location.href,
        fileName: suggestedFileName(link, parsedURL),
      }).then(result => {
        if (result?.ok && result?.data?.taken) return;
        replayClick(link, parsedURL);
      }, () => {
        replayClick(link, parsedURL);
      }).finally(() => {
        inFlightClicks.delete(parsedURL.href);
      });
    }, true);
  }
  document.addEventListener('pointermove', event => {
    for (const overlay of overlays.values()) overlay.track(event.clientX, event.clientY);
  }, { capture: true, passive: true });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape') for (const overlay of overlays.values()) overlay.close();
  });
  document.addEventListener('yt-navigate-finish', () => {
    for (const overlay of overlays.values()) overlay.close();
    schedule();
  });
  document.addEventListener('fullscreenchange', schedule);
  addEventListener('scroll', schedule, true);
  addEventListener('resize', schedule);
  new MutationObserver(records => {
    if (records.some(record => !record.target.closest?.('stow-video-download'))) schedule();
  }).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style', 'src', 'hidden'] });

  chrome.storage.local.get(['mediaEnabled', 'capture', 'authToken']).then(({ mediaEnabled: saved = false, capture = true, authToken = '' }) => {
    mediaEnabled = Boolean(saved);
    captureReady = capture !== false && Boolean(authToken);
    scan();
  }).catch(() => {});
  chrome.storage.onChanged.addListener((changes, area) => {
    if (area !== 'local') return;
    if (Object.hasOwn(changes, 'mediaEnabled')) {
      mediaEnabled = Boolean(changes.mediaEnabled.newValue);
      scan();
    }
    if (Object.hasOwn(changes, 'capture') || Object.hasOwn(changes, 'authToken')) {
      chrome.storage.local.get(['capture', 'authToken']).then(({ capture = true, authToken = '' }) => {
        captureReady = capture !== false && Boolean(authToken);
      }).catch(() => {});
    }
  });
  send({ type: 'ping' }).then(result => {
    if (result?.ok) {
      mediaEnabled = Boolean(result.data?.mediaEnabled);
      scan();
    }
  }).catch(() => {});
})();
