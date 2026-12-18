# Holen local API

The Holen app listens on `http://127.0.0.1:47832`. The browser extension is its only client.

Every request must carry the header `X-Holen-Client: extension` and `Host: 127.0.0.1:47832`. A request with an
`Origin` header must come from a `chrome-extension://` origin. Anything else gets `403`.
Holen answers `OPTIONS` with `403` and sends no CORS headers, so web pages cannot call the API.
Bodies are JSON (`Content-Type: application/json`). Errors are `{"error": "<message>"}` with a 4xx or 5xx status.

## GET /v1/ping

`{"app": "Holen", "version": "1.0"}`

## POST /v1/media/probe

Request: `{"pageURL": "https://www.youtube.com/watch?v=...", "cookies": [...]}`

`cookies` is optional: the browser's cookies for the page, as `chrome.cookies` reports them
(`name`, `value`, `domain`, `path`, `secure`, `expirationDate`). Holen passes them to yt-dlp so signed-in
users get past YouTube's bot check. Holen writes them to a file only it can read and deletes it when it restarts.

Response:

```json
{
  "title": "Big Buck Bunny",
  "options": [
    {"id": "299+140", "label": "MP4 1080p", "detail": "255 MB"},
    {"id": "140", "label": "M4A audio", "detail": "9.8 MB"}
  ]
}
```

Options are sorted best first. `id` is opaque. Probing can take up to 20 seconds.

## POST /v1/media/download

Request: `{"pageURL": "...", "optionID": "299+140"}`. Response: `{"ok": true}`.

Holen then shows its Download File Info dialog, unless the user turned it off. `/v1/download` does the same.

## POST /v1/download

Request:

```json
{"url": "https://example.com/file.zip", "referrer": "https://example.com/", "fileName": "file.zip", "cookies": "a=b; c=d", "userAgent": "Mozilla/5.0 ..."}
```

Only `url` is required. `mime` is the type the browser saw, if any.

Before accepting, Holen fetches the first byte with a plain GET. If that fails, or returns a web page when the
browser saw another type, Holen answers `422` and the extension leaves the download with the browser.
Response: `{"ok": true}`.

## Launching the app

Holen registers the URL scheme `holen://`. Opening `holen://open` launches the app.
