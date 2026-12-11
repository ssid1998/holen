# MDM Chromium extension

Load this directory as an unpacked extension in `chrome://extensions` with Developer mode enabled. MDM listens on `http://127.0.0.1:47321`. The toolbar popup shows its connection status and stores the capture setting locally.

Hover a video at least 240 by 135 pixels to reveal **Download**. Select a quality to send it to MDM. If the app cannot probe an HTTP video file, the menu offers that file directly. When the app is offline, the menu offers **Open MDM** and retries after launch.

`background.js` owns API requests, cookies, browser download capture, and the link context menu. It sends the download to MDM before canceling and erasing the browser copy. Failed handoffs leave the browser download in place. `content.js` owns one closed Shadow DOM overlay per video, including fullscreen placement and YouTube navigation cleanup. `popup.html`, `popup.css`, and `popup.js` implement the toolbar popup.

## Run the browser proof

Run these commands from the checkout root. Node.js, npm, and ffmpeg must be installed.

```sh
npm install --prefix Extension/test
PLAYWRIGHT_BROWSERS_PATH="$PWD/Extension/test/node_modules/.cache/ms-playwright" Extension/test/node_modules/.bin/playwright install chromium
node Extension/test/e2e.mjs
```

The test starts the contract mock on port 47321, generates a four-second MP4, serves a local video page, and launches Chromium with the unpacked extension. Keep MDM stopped so the mock can bind its port. Chromium uses a fresh persistent profile under the ignored artifacts directory. Set `HEADED=1` to show the browser. The default uses Chromium's new headless mode with extensions enabled.

The test checks the closed shadow root through CDP and clicks its controls using mouse coordinates. It covers hover, quality selection, direct-file fallback, cookies, download capture, persisted settings, fullscreen, SPA replacement, and offline behavior. It then tries the real YouTube watch page with the mock API. A blocked YouTube attempt is reported separately and saved as a screenshot.

Screenshots, the generated video, browser profiles, API request logs, and `test-output.txt` are in `test/artifacts/`. That directory and `test/node_modules/` are gitignored.

Run `node Extension/test/mock-server.mjs` for a standalone logging mock. Run `node Extension/test/generate-icons.mjs` to regenerate the four PNG icons without dependencies.
