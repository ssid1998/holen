# Holen Chromium extension

Load this directory as an unpacked extension in `chrome://extensions` with Developer mode enabled (supports Chrome, Brave, Dia, and Arc). Its extension ID is pinned via `"key"` in `manifest.json` (`hhcbngbkcdoheoaeookijgabbcgdgnbp`), and Holen listens on `http://127.0.0.1:47832`.

The toolbar popup handles one-time pairing, shows connection status, lets you toggle browser download capture, and lets you override the `Source App` label (`Auto`, `Chrome`, `Brave`, `Dia`, `Arc`).

The video Download overlay is hidden automatically when Holen's Media toggle is **OFF** (the default). When Media is **ON**, hovering a video at least 240 by 135 pixels reveals **Download** to probe and send video qualities or sniffed streams to Holen.

`background.js` owns API requests, pairing tokens, cookies, browser download capture (`sourceApp` + optional `tag`), and the link context menu. `content.js` owns one closed Shadow DOM overlay per video. `popup.html`, `popup.css`, and `popup.js` implement the toolbar popup.
