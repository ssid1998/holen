(() => {
  const overlays = new Map();
  // Holen needle mark (video overlay Option A): the bare amber needle
  // (exact Figma path, Logo Exploration 1:2697) with no box of its own —
  // the flat dark button container is the tile. No gradients or shadows,
  // matching the app's flat design language.
  const holenNeedle = '<svg class="needle" viewBox="0 0 160 144" aria-hidden="true"><path fill="#f59e0b" d="M79.8618 0C82.147 0 82.9087 2.53907 83.4165 8.125L88.2407 81.2499C88.7485 88.3593 92.3032 89.6288 95.604 83.789L110.077 59.414C111.854 56.3671 115.155 58.1445 113.885 61.4453L104.237 89.3749C102.459 94.7069 104.998 97.246 110.331 94.9609L155.526 74.1406C159.334 72.3632 161.366 76.4257 158.065 79.2187L90.5259 137.109C83.6704 142.949 76.0532 142.949 69.1978 137.109L1.65876 79.2187C0.389234 72.3632 -1.64201 76.4257 4.19782 74.1406L49.3931 94.9609C54.7251 97.246 57.2642 94.7069 55.4868 89.3749L45.8384 61.4453C44.5689 58.1445 47.8697 56.3671 49.647 59.414L64.1196 83.789C67.4204 89.6288 70.9751 88.3593 71.4829 81.2499L76.3071 8.125C77.5766 0 76.8149 2.53907 79.8618 0Z"/></svg>';
  const send = message => chrome.runtime.sendMessage(message);
  const http = url => /^https?:\/\//i.test(url || '');
  const isWebKitBrowser = Boolean(globalThis.__searchShim || globalThis.__searchStorageGuard || globalThis.__searchKept) ||
    (!/\bChrome\b/i.test(navigator.userAgent || '') && (/\bSafari\b/i.test(navigator.userAgent || '') || /\bAppleWebKit\b/i.test(navigator.userAgent || '')));
  const downloadPathExt = /\.(dmg|pkg|zip|tar|gz|tgz|bz2|xz|zst|7z|rar|iso|img|exe|msi|deb|rpm|appimage|apk|ipa|whl|jar|vsix|safetensors|gguf|onnx|bin|pt|pth|ckpt|parquet|h5|hdf5|pkl|torrent|mp3|wav|flac|m4a|mp4|mov|mkv|webm|avi|epub|csv|xlsx|docx|pptx)$/i;
  let scheduled = false;
  let mediaEnabled = false;
  let captureReady = false;
  let contextMenuReady = false;
  let bypassNextClick = false;
  const inFlightClicks = new Set();

  function isDownloadLink(link, parsedURL) {
    if (link.hasAttribute('download')) return true;
    return urlLooksLikeDownload(parsedURL);
  }

  // URL-only download check, shared by anchors and data-attribute widgets.
  function urlLooksLikeDownload(parsedURL) {
    const dl = (parsedURL.searchParams.get('download') || parsedURL.searchParams.get('dl') || '').toLowerCase();
    if (dl === '1' || dl === 'true') return true;
    const disp = (parsedURL.searchParams.get('response-content-disposition') || parsedURL.searchParams.get('content-disposition') || '').toLowerCase();
    if (disp.includes('attachment')) return true;
    return downloadPathExt.test(parsedURL.pathname);
  }

  // Some sites trigger downloads from JS widgets (div/button) that carry
  // the file URL in a data attribute instead of an anchor. Walk the real
  // click path (shadow-aware) for such an attribute.
  function dataDownloadURL(event) {
    const names = ['data-download-url', 'data-download-href', 'data-url', 'data-href', 'data-link'];
    let path = [];
    try { path = event.composedPath?.() ?? []; } catch {}
    if (!path.length) {
      let n = event.target instanceof Element ? event.target : event.target?.parentElement;
      while (n) { path.push(n); n = n.parentElement; }
    }
    for (const node of path) {
      if (!node || typeof node.getAttribute !== 'function') continue;
      for (const name of names) {
        let value = null;
        try { value = node.getAttribute(name); } catch {}
        if (value && /^https?:\/\//i.test(value)) return value;
      }
    }
    return null;
  }

  function suggestedFileNameFromURL(parsedURL) {
    const raw = parsedURL.pathname.split('/').filter(Boolean).pop() || '';
    try { return decodeURIComponent(raw) || 'download'; } catch { return raw || 'download'; }
  }

  // Re-dispatch a widget click Holen rejected, so the page's own handler
  // still runs (bypassNextClick stops our own listener re-intercepting).
  function replayWidgetClick(event) {
    const t = event.target;
    if (!(t instanceof Element)) return;
    bypassNextClick = true;
    try {
      t.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window, button: event.button, buttons: event.buttons, clientX: event.clientX, clientY: event.clientY, ctrlKey: event.ctrlKey, shiftKey: event.shiftKey, altKey: event.altKey, metaKey: event.metaKey }));
    } catch {
      try { t.click?.(); } catch {}
    } finally { bypassNextClick = false; }
  }

  // Files browsers often view inline (PDF/text) or serve without a download
  // hint: probe the real Content-Disposition before taking the click, so
  // inline files still open in the browser and attachments reach Holen.
  const probePathExt = /\.(pdf|txt|json|md|markdown|doc|xls|ppt|rtf|odt|ods|odp|djvu|log)$/i;
  function isProbeCandidate(link, parsedURL) {
    if (probePathExt.test(parsedURL.pathname)) return true;
    if (parsedURL.searchParams.has('download') || parsedURL.searchParams.has('dl') || parsedURL.searchParams.has('export')) return true;
    return /(^|\/)download(\/|$)/i.test(parsedURL.pathname);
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
    const host = document.createElement('holen-video-download');
    host.style.cssText = 'all:initial!important;position:fixed!important;z-index:2147483647!important;pointer-events:none!important;';
    const root = host.attachShadow({ mode: 'closed' });
    root.innerHTML = `<style>
      :host { color-scheme:dark; } * { box-sizing:border-box; }
      button { font:500 12px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;color:#dadada;cursor:pointer;border:0; }
      .action { position:relative;width:120px;height:32px;padding:0;background:transparent;opacity:0;transform:scale(.96);transform-origin:right center;pointer-events:none;transition:opacity .24s cubic-bezier(.22,1,.36,1),transform .24s cubic-bezier(.22,1,.36,1); }
      .action.visible { opacity:.5;transform:scale(1);pointer-events:auto; }
      .action.expanded { opacity:1; }
      .action:active { transform:scale(.97);transition-duration:.11s; }
      .action .shell { position:absolute;inset:0;display:flex;align-items:center;justify-content:flex-end;border-radius:8px;background:#1e1e1e;box-shadow:inset 0 0 0 1px #363636;clip-path:inset(0 0 0 88px round 8px);transition:clip-path .18s cubic-bezier(.22,1,.36,1),background .14s ease; }
      .action.expanded .shell { background:#262626;clip-path:inset(0 0 0 0 round 8px);transition-duration:.22s; }
      .action .labelwrap { display:flex;align-items:center;gap:10px;padding-left:12px;opacity:0;transform:translateX(6px);pointer-events:none;transition:opacity .13s ease,transform .18s cubic-bezier(.22,1,.36,1); }
      .action.expanded .labelwrap { opacity:1;transform:translateX(0);transition:opacity .16s ease .03s,transform .2s cubic-bezier(.22,1,.36,1) .02s; }
      .action .label { font-size:13px;font-weight:500;color:#dadada;white-space:nowrap; }
      .action .divider { width:1px;height:14px;background:#363636;flex:none; }
      .action .slot { width:32px;height:32px;flex:none;display:grid;place-items:center; }
      .needle { width:19px;height:17px;display:block; }
      .row:hover { background:#363636; }
      button:focus-visible { outline:2px solid #f59e0b;outline-offset:2px; }
      .menu { position:absolute;right:0;top:38px;width:284px;max-width:calc(100vw - 24px);max-height:60vh;overflow:auto;border:1px solid #363636;border-radius:10px;background:#262626;padding:6px;pointer-events:auto;font:12px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;color:#dadada;transform-origin:top right; }
      [hidden] { display:none!important; }
      .title { padding:8px 10px;color:#bababa;font-weight:600;overflow-wrap:anywhere;border-bottom:1px solid #363636;margin-bottom:2px; }
      .row { width:100%;display:flex;align-items:center;justify-content:space-between;gap:12px;text-align:left;padding:8px 10px;border-radius:4px;background:transparent; }
      .detail { font-size:11px;color:#999999;white-space:nowrap;font-variant-numeric:tabular-nums; }
      .status { padding:10px;line-height:1.45;color:#bababa;overflow-wrap:anywhere; }
      .spinner { display:inline-block;width:11px;height:11px;margin-right:8px;border:2px solid #5a5a5a;border-top-color:#f59e0b;border-radius:50%;animation:spin .8s linear infinite; }
      @keyframes spin { to { transform:rotate(360deg); } }
    </style><button class="action" aria-label="Download this video with Holen" aria-haspopup="menu" aria-expanded="false"><span class="shell"><span class="labelwrap"><span class="label">Download</span><span class="divider"></span></span><span class="slot">${holenNeedle}</span></span></button><div class="menu" role="menu" hidden></div>`;
    const actionBtn = root.querySelector('.action');
    const menu = root.querySelector('.menu');
    let generation = 0;
    let hovered = false;
    let idleHidden = false;
    let hideTimer = null;
    let exitGraceTimer = null;
    let tileHovered = false;
    let tileFocused = false;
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
    actionBtn.addEventListener('mouseenter', () => {
      tileHovered = true;
      if (exitGraceTimer) { clearTimeout(exitGraceTimer); exitGraceTimer = null; }
      update();
    });
    actionBtn.addEventListener('mouseleave', () => {
      tileHovered = false;
      if (!exitGraceTimer) exitGraceTimer = setTimeout(() => { exitGraceTimer = null; update(); }, 120);
      update();
    });
    actionBtn.addEventListener('focus', () => { tileFocused = true; update(); });
    actionBtn.addEventListener('blur', () => { tileFocused = false; update(); });
    function track(x, y) {
      if (!mediaEnabled) return;
      const rect = video.getBoundingClientRect();
      const inside = x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;
      if (inside) {
        const wasIdle = idleHidden;
        idleHidden = false;
        if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
        if (!menu.hidden) return;
        hideTimer = setTimeout(() => {
          hideTimer = null;
          if (tileHovered || tileFocused || !menu.hidden) return;
          idleHidden = true;
          update();
        }, 3000);
        if (!hovered || wasIdle) {
          hovered = true;
          update();
          if (!wasIdle && rect.width >= 240 && rect.height >= 135) probeFor(pageURL(video)).catch(() => {});
        }
      } else if (hovered) {
        hovered = false;
        if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
        update();
      }
    }
    const resize = new ResizeObserver(schedule);
    resize.observe(video);

    function update() {
      if (!mediaEnabled) {
        host.style.setProperty('display', 'none', 'important');
        actionBtn.classList.remove('visible');
        actionBtn.classList.remove('expanded');
        if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
        if (exitGraceTimer) { clearTimeout(exitGraceTimer); exitGraceTimer = null; }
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
      // Option A states: fully hidden until the pointer moves over the
      // video (faint 50% tile), expanding to full opacity with the
      // Download label on tile hover/focus or while the menu is open.
      // Gone again when the pointer leaves the video or stays still
      // over it for 3 seconds. The needle slot stays pinned at the
      // right edge in every state, so the button never moves under
      // the pointer; expansion is a GPU clip-path reveal to the left.
      const menuOpen = !menu.hidden;
      const show = menuOpen || (hovered && !idleHidden);
      actionBtn.classList.toggle('visible', show);
      actionBtn.classList.toggle('expanded', menuOpen || tileHovered || tileFocused || exitGraceTimer !== null);
      host.style.setProperty('left', `${Math.max(8, Math.min(innerWidth - 128, rect.right - 132))}px`, 'important');
      actionBtn.tabIndex = visible ? 0 : -1;
    }
    update();
    return { host, close, update, track, destroy() {
      close();
      if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
      if (exitGraceTimer) { clearTimeout(exitGraceTimer); exitGraceTimer = null; }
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
    function captureDownload(message, fallback) {
      if (inFlightClicks.has(message.url)) return;
      inFlightClicks.add(message.url);
      send(message).then(result => {
        if (!(result?.ok && result?.data?.taken)) fallback();
      }, () => fallback()).finally(() => {
        inFlightClicks.delete(message.url);
      });
    }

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
      if (link) {
        let parsedURL;
        try {
          parsedURL = new URL(link.href, location.href);
        } catch {
          return;
        }
        if (!http(parsedURL.href)) return;
        const immediate = isDownloadLink(link, parsedURL);
        if (!immediate && !isProbeCandidate(link, parsedURL)) return;
        event.preventDefault();
        captureDownload({
          type: immediate ? 'captureClick' : 'captureProbe',
          url: parsedURL.href,
          referrer: location.href,
          fileName: suggestedFileName(link, parsedURL),
        }, () => replayClick(link, parsedURL));
        return;
      }
      // No anchor: a JS download widget may carry the file URL in a data
      // attribute. Only take the click when the URL is unambiguously a
      // file, so ordinary buttons/navigation are never hijacked.
      const widgetURL = dataDownloadURL(event);
      if (!widgetURL) return;
      let parsedWidget;
      try {
        parsedWidget = new URL(widgetURL, location.href);
      } catch {
        return;
      }
      if (!http(parsedWidget.href) || !urlLooksLikeDownload(parsedWidget)) return;
      event.preventDefault();
      captureDownload({
        type: 'captureClick',
        url: parsedWidget.href,
        referrer: location.href,
        fileName: suggestedFileNameFromURL(parsedWidget),
      }, () => replayWidgetClick(event));
    }, true);

    // Right-click "Download" in WebKit browsers (Search/Safari) is handled
    // by the browser itself (its Save panel) and reaches neither page click
    // handlers nor the downloads filename hook. For download links and
    // images, show a small Holen menu instead; the browser download remains
    // available as an explicit fallback item.
    let contextMenuHost = null;
    function closeContextMenu() {
      contextMenuHost?.remove();
      contextMenuHost = null;
    }
    function browserDownload(url, fileName) {
      const anchor = document.createElement('a');
      anchor.href = url;
      if (fileName) anchor.setAttribute('download', fileName);
      document.body?.appendChild(anchor);
      bypassNextClick = true;
      try { anchor.click(); } finally { bypassNextClick = false; anchor.remove(); }
    }
    function copyText(text) {
      try { navigator.clipboard?.writeText(text)?.catch?.(() => {}); } catch {}
    }
    function showContextMenu(event, items) {
      closeContextMenu();
      const host = document.createElement('holen-holen-context-menu');
      host.style.cssText = 'all:initial!important;position:fixed!important;z-index:2147483647!important;';
      const root = host.attachShadow({ mode: 'closed' });
      const style = document.createElement('style');
      style.textContent = `
        :host { color-scheme: light dark; }
        .menu { min-width: 230px; max-width: 264px; background: rgba(38,38,40,.97); border: 1px solid rgba(255,255,255,.14); border-radius: 10px; padding: 4px; box-shadow: 0 10px 32px rgba(0,0,0,.38); font: 13px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif; }
        .item { display: flex; width: 100%; align-items: center; gap: 8px; padding: 7px 10px; border: 0; border-radius: 6px; background: transparent; color: #f2f2f2; text-align: left; cursor: pointer; font: inherit; }
        .item:hover,.item:focus-visible { background: #3d6bd8; outline: none; }
        .item.primary { font-weight: 600; }
        .sep { height: 1px; margin: 4px 8px; background: rgba(255,255,255,.16); }`;
      const menu = document.createElement('div');
      menu.setAttribute('role', 'menu');
      menu.className = 'menu';
      for (const item of items) {
        if (item === 'separator') {
          const sep = document.createElement('div');
          sep.className = 'sep';
          menu.appendChild(sep);
          continue;
        }
        const button = document.createElement('button');
        button.className = item.primary ? 'item primary' : 'item';
        button.setAttribute('role', 'menuitem');
        button.textContent = item.label;
        button.addEventListener('click', () => { closeContextMenu(); item.action(); });
        menu.appendChild(button);
      }
      root.appendChild(style);
      root.appendChild(menu);
      document.documentElement.appendChild(host);
      contextMenuHost = host;
      const width = 272;
      const height = items.length * 36 + 12;
      host.style.setProperty('left', `${Math.max(8, Math.min(event.clientX, innerWidth - width - 8))}px`, 'important');
      host.style.setProperty('top', `${Math.max(8, Math.min(event.clientY, innerHeight - height - 8))}px`, 'important');
    }
    document.addEventListener('pointerdown', event => {
      if (!contextMenuHost) return;
      if (!(event.composedPath?.() || []).includes(contextMenuHost)) closeContextMenu();
    }, true);
    document.addEventListener('keydown', event => {
      if (event.key === 'Escape') closeContextMenu();
    });
    addEventListener('scroll', closeContextMenu, true);
    addEventListener('resize', closeContextMenu);

    document.addEventListener('contextmenu', event => {
      if (event.defaultPrevented) return;
      if (!captureReady) {
        // Pairing/capture state may have been recorded after this tab's
        // content script loaded (or its first storage read raced the
        // browser). Re-read now so the next right-click in this tab works
        // without reloading the page; this click keeps the native menu.
        try {
          chrome.storage.local.get(['capture', 'authToken', 'contextMenuReady']).then(({ capture = true, authToken = '', contextMenuReady: menuReady = false }) => {
            captureReady = capture !== false && Boolean(authToken);
            contextMenuReady = Boolean(menuReady);
          }).catch(() => {});
        } catch {}
        return;
      }
      if (contextMenuReady) {
        // The background worker registered "Download with Holen" as a
        // native context-menu item, so the browser's own menu will show
        // with that item inside it. Keep the native menu untouched
        // instead of replacing it with our small custom one.
        return;
      }
      const target = event.target instanceof Element ? event.target : event.target?.parentElement;
      // Shadow-aware lookup: event.target is retargeted to the shadow host
      // when a picture or link inside a shadow tree is right-clicked, so
      // closest() from the target alone misses it. The composed path still
      // lists the real elements for open shadow roots. Pictures can also be
      // SVG <image> elements or CSS backgrounds, which a plain.closest('img')
      // search never sees — Search's native menu offers Download Image for
      // all of them, so this menu must too.
      const path = event.composedPath?.() || [];
      const pathElements = path.filter(node => node && typeof node === 'object' && (node.tagName || node.closest));
      const image = pathElements.find(node => node.tagName === 'IMG') || target?.closest?.('img');
      const svgImage = pathElements.find(node => node.tagName === 'image') || target?.closest?.('image');
      const link = pathElements.find(node => (node.tagName === 'A' || node.tagName === 'AREA') && node.hasAttribute?.('href')) || target?.closest?.('a[href]');
      const resolveHTTP = raw => {
        if (!http(raw)) return null;
        try { return new URL(raw, location.href).href; } catch { return null; }
      };
      const imageSrcOf = () => {
        if (image) return resolveHTTP(image.currentSrc || image.src);
        if (svgImage) return resolveHTTP(svgImage.href?.baseVal || svgImage.getAttribute?.('href') || svgImage.getAttribute?.('xlink:href'));
        return null;
      };
      const backgroundSrcOf = () => {
        if (typeof getComputedStyle !== 'function') return null;
        for (const el of pathElements) {
          try {
            const bg = getComputedStyle(el).backgroundImage || '';
            const match = /url\(["']?([^"')]+)["']?\)/.exec(bg);
            if (match) {
              const resolved = resolveHTTP(match[1]);
              if (resolved) return resolved;
            }
          } catch {}
        }
        return null;
      };
      const items = [];
      const imageItems = src => {
        let fileName;
        try { fileName = decodeURIComponent(new URL(src).pathname.split('/').pop()) || undefined; } catch {}
        items.push(
          { label: 'Download with Holen', primary: true, action: () => captureDownload({ type: 'captureClick', url: src, referrer: location.href, fileName }, () => browserDownload(src, fileName)) },
          { label: 'Save with Browser…', action: () => browserDownload(src, fileName) },
          'separator',
          { label: 'Open Image in New Window', action: () => window.open(src, '_blank') },
          { label: 'Copy Image Address', action: () => copyText(src) },
        );
      };
      const src = imageSrcOf();
      if (src) {
        imageItems(src);
      } else if (link) {
        let parsedURL = null;
        try { parsedURL = new URL(link.href, location.href); } catch {}
        if (parsedURL && http(parsedURL.href)) {
          const immediate = isDownloadLink(link, parsedURL);
          if (immediate || isProbeCandidate(link, parsedURL)) {
            items.push(
              { label: 'Download with Holen', primary: true, action: () => captureDownload({ type: immediate ? 'captureClick' : 'captureProbe', url: parsedURL.href, referrer: location.href, fileName: suggestedFileName(link, parsedURL) }, () => replayClick(link, parsedURL)) },
              { label: 'Save with Browser…', action: () => replayClick(link, parsedURL) },
              'separator',
              { label: 'Open Link in New Tab', action: () => window.open(parsedURL.href, '_blank') },
              { label: 'Copy Link Address', action: () => copyText(parsedURL.href) },
            );
          }
        }
      }
      if (!items.length) {
        const bgSrc = backgroundSrcOf();
        if (bgSrc) imageItems(bgSrc);
      }
      if (!items.length) return;
      event.preventDefault();
      event.stopPropagation();
      showContextMenu(event, items);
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
    if (records.some(record => !record.target.closest?.('holen-video-download'))) schedule();
  }).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style', 'src', 'hidden'] });

  chrome.storage.local.get(['mediaEnabled', 'capture', 'authToken', 'contextMenuReady']).then(({ mediaEnabled: saved = false, capture = true, authToken = '', contextMenuReady: menuReady = false }) => {
    mediaEnabled = Boolean(saved);
    captureReady = capture !== false && Boolean(authToken);
    contextMenuReady = Boolean(menuReady);
    scan();
  }).catch(() => {});
  chrome.storage.onChanged.addListener((changes, area) => {
    if (area !== 'local') return;
    if (Object.hasOwn(changes, 'mediaEnabled')) {
      mediaEnabled = Boolean(changes.mediaEnabled.newValue);
      scan();
    }
    if (Object.hasOwn(changes, 'capture') || Object.hasOwn(changes, 'authToken') || Object.hasOwn(changes, 'contextMenuReady')) {
      chrome.storage.local.get(['capture', 'authToken', 'contextMenuReady']).then(({ capture = true, authToken = '', contextMenuReady: menuReady = false }) => {
        captureReady = capture !== false && Boolean(authToken);
        contextMenuReady = Boolean(menuReady);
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
