(() => {
  const overlays = new Map();
  const arrow = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><path d="M12 3v12m-5-5 5 5 5-5M5 16v5h14v-5"/></svg>';
  const send = message => chrome.runtime.sendMessage(message);
  const http = url => /^https?:\/\//i.test(url || '');
  let scheduled = false;
  // Probing a page takes a couple of seconds, so it starts on hover and the click reuses the result.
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

  // Feeds show many videos on one page, so a video's address is the post it sits in, not the page.
  // Each entry matches a post's own link path on that site.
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
    // YouTube's main player belongs to the page; its sidebar is full of other videos' links.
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
    const host = document.createElement('mdm-video-download');
    host.style.cssText = 'all:initial!important;position:fixed!important;z-index:2147483647!important;pointer-events:none!important;';
    const root = host.attachShadow({ mode: 'closed' });
    root.innerHTML = `<style>
      :host { color-scheme:dark; } * { box-sizing:border-box; }
      button { font:500 13px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;color:#fff;cursor:pointer;border:0; }
      .pill { display:flex;gap:7px;align-items:center;padding:8px 12px;border-radius:20px;background:rgba(24,27,34,.88);box-shadow:0 2px 12px #0005;backdrop-filter:blur(12px);opacity:0;transition:opacity .16s;pointer-events:none; }
      .pill.visible,.pill:focus-visible { opacity:1;pointer-events:auto; } button:hover { background:#343c4d; } button:focus-visible { outline:2px solid #7daeff;outline-offset:2px; }
      .menu { position:absolute;right:0;top:42px;width:290px;max-width:calc(100vw - 24px);max-height:60vh;overflow:auto;border:1px solid #ffffff24;border-radius:12px;background:#1b1e26;box-shadow:0 8px 32px #0007;padding:6px;pointer-events:auto;font:13px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;color:#e8eaf0; }
      [hidden] { display:none!important; } .title { padding:9px 10px;color:#abb4c5;font-weight:600;overflow-wrap:anywhere; }
      .row { width:100%;display:flex;align-items:center;justify-content:space-between;gap:12px;text-align:left;padding:11px 10px;border-radius:7px;background:transparent; } .detail { font-size:12px;color:#a7b2c5;white-space:nowrap; } .status { padding:12px 10px;line-height:1.5;overflow-wrap:anywhere; } .spinner { display:inline-block;width:12px;height:12px;margin-right:8px;border:2px solid #72809b;border-top-color:#fff;border-radius:50%;animation:spin .8s linear infinite; } @keyframes spin { to { transform:rotate(360deg); } }
    </style><button class="pill" aria-label="Download this video" aria-haspopup="menu" aria-expanded="false">${arrow}Download</button><div class="menu" role="menu" hidden></div>`;
    const pill = root.querySelector('.pill');
    const menu = root.querySelector('.menu');
    let generation = 0;
    let hovered = false;
    let snapshot;

    function close() {
      generation++;
      menu.hidden = true;
      pill.setAttribute('aria-expanded', 'false');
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
      status('Sending to MDM…', true);
      try {
        const result = await send(message);
        if (generation !== token) return;
        if (!result.ok) { status(result.error); return; }
        // MDM takes over with its own Download File Info window, so the menu just goes away.
        close();
      } catch {
        if (generation === token) status('Reload this page to reconnect to MDM');
      }
    }
    // yt-dlp didn't recognize the page, so offer what the browser itself loaded for this tab:
    // stream playlists (probed by MDM for their qualities) and plain video files.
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
        // The first playlist is normally the master list of qualities; later ones are single levels of it.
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
        } else if (result.code === 'unreachable') {
          status("MDM isn't running");
          row('Open MDM', '', async () => {
            const opening = await send({ type: 'open' });
            if (token !== generation) return;
            if (!opening.ok) { status(opening.error); return; }
            status('Waiting for MDM…', true);
            for (let attempt = 0; attempt < 6 && token === generation; attempt++) {
              await new Promise(resolve => setTimeout(resolve, 1000));
              if (token !== generation) return;
              const ping = await send({ type: 'ping' });
              if (ping.ok) { await probe(token); return; }
            }
            if (token === generation) status("MDM isn't running. Open MDM and try again.");
          });
        } else {
          await showSniffed(result.error, token);
        }
      } catch {
        if (token === generation) status('Reload this page to reconnect to MDM');
      }
      update();
    }
    pill.addEventListener('click', () => {
      if (!menu.hidden) { close(); return; }
      for (const overlay of overlays.values()) overlay.close();
      snapshot = { pageURL: pageURL(video), referrer: location.href, source: video.currentSrc };
      menu.hidden = false;
      pill.setAttribute('aria-expanded', 'true');
      probe(++generation);
      update();
    });
    // Players stack controls and ads over the <video>, so hover is decided by geometry, not by events on it.
    function track(x, y) {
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
      const rect = video.getBoundingClientRect();
      const style = getComputedStyle(video);
      const visible = rect.width >= 240 && rect.height >= 135 && rect.bottom > 0 && rect.top < innerHeight && rect.right > 0 && rect.left < innerWidth && style.visibility === 'visible' && style.display !== 'none';
      const fullscreen = document.fullscreenElement;
      const parent = fullscreen && fullscreen.contains(video) ? fullscreen : document.documentElement;
      if (host.parentNode !== parent) parent.append(host);
      host.style.setProperty('display', visible ? 'block' : 'none', 'important');
      host.style.setProperty('top', `${Math.max(8, rect.top + 12)}px`, 'important');
      host.style.setProperty('left', `${Math.max(8, Math.min(innerWidth - 116, rect.right - 116))}px`, 'important');
      pill.classList.toggle('visible', hovered || !menu.hidden);
      pill.tabIndex = visible ? 0 : -1;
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
    if (records.some(record => !record.target.closest?.('mdm-video-download'))) schedule();
  }).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style', 'src', 'hidden'] });
  scan();
})();
