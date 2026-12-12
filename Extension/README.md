# Holen Chromium extension

Load this folder unpacked from `chrome://extensions` with Developer mode on. Works in Chrome, Brave, Dia, and Arc. The extension ID is pinned in `manifest.json` (`hhcbngbkcdoheoaeookijgabbcgdgnbp`), and Holen listens on `http://127.0.0.1:47832`.

The popup pairs the extension with Holen, shows connection status, toggles browser download capture, and sets the Source App label: Auto, Chrome, Brave, Dia, or Arc.

- **Media off (default):** no video overlay appears.
- **Media on:** hovering a video of at least 240 by 135 pixels shows **Download** to send that video or its sniffed streams to Holen.

`background.js` handles API requests, pairing tokens, cookies, download capture, and the link context menu. `content.js` owns one closed Shadow DOM overlay per video. The popup is `popup.html`, `popup.css`, and `popup.js`.
