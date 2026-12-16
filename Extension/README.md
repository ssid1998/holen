# Holen browser extension

Load this directory as an unpacked extension in `chrome://extensions` with Developer mode enabled (Chrome, Brave, Dia, Arc) or in WebKit browsers such as **Search** (and Safari Web Extension contexts). Chromium builds pin the extension ID via `"key"` in `manifest.json` (`hhcbngbkcdoheoaeookijgabbcgdgnbp`), while WebKit/Search extensions pair dynamically with their own `chrome-extension://` or `safari-web-extension://` origin on `http://127.0.0.1:47832`.

The toolbar popup handles one-time pairing, shows connection status, lets you toggle browser download capture, and lets you override the `Source App` label (`Auto`, `Chrome`, `Brave`, `Dia`, `Arc`, `Search`, `Safari`).

The video Download overlay is hidden automatically when Holen's Media toggle is **OFF** (the default). When Media is **ON**, hovering a video at least 240 by 135 pixels reveals **Download** to probe and send video qualities or sniffed streams to Holen.

`background.js` owns API requests, pairing tokens, cookies, Chromium `onDeterminingFilename` download handoff, WebKit `captureClick` handoff (`sourceApp` + optional `tag`), and the extension context menu. `content.js` owns WebKit download-link click capture, WebKit right-click handling for download links and images (the background "Download with Holen" item inside the browser's own menu when registered; otherwise a small replacement menu, since WebKit context-menu downloads bypass page clicks and the downloads hook), and one closed Shadow DOM overlay per video. `popup.html`, `popup.css`, and `popup.js` implement the toolbar popup. Note for Search/WebKit: unpacked extension files are cached, so after updating the folder, reload the Holen extension once in the browser's Extensions settings.
