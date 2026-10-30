# MDM: Mac Download Manager

A fast download manager for macOS, in the spirit of Internet Download Manager.

![MDM downloading over 8 connections](docs/app.png)

- **Fast.** Each file downloads over 8 connections, and a finished connection takes over half of the slowest one. A YouTube stream that runs at 0.8 MB/s over one connection downloads at about 11 MB/s.
- **Download button on videos.** The browser extension adds a Download button to videos. Pick a quality and MDM does the rest. It works on YouTube, X, and the other sites [yt-dlp](https://github.com/yt-dlp/yt-dlp) supports. On other pages it offers the streams and video files the page itself loaded.
- **Every download in one place.** Browser downloads go to MDM before the browser asks where to save them. MDM sorts them into Video, Music, Documents, Compressed, and Programs.
- **Pause and resume.** Downloads continue where they stopped, even after you quit MDM. Expired YouTube links refresh themselves.
- **Works around DNS blocks.** MDM looks sites up over encrypted DNS (Cloudflare 1.1.1.1), like the "Use secure DNS" setting in Chrome and Brave.
- **Menu bar.** The total speed shows in the menu bar, with active downloads one click away.

![The Download button on a YouTube video](docs/youtube-menu.png)

Each download asks where to save it, shows its progress in a details drawer (or its own window, with a speed limiter), and tells you when it's done. Each pop-up can be turned off in Options.

| Download File Info | Progress | Download complete |
|---|---|---|
| ![](docs/download-file-info.png) | ![](docs/progress.png) | ![](docs/complete.png) |

## Install

1. Download `MDM.zip` from [Releases](https://github.com/rizaardiyanto1412/mdm/releases), unzip it, and move MDM to Applications.
2. MDM is not notarized. If macOS blocks it, open System Settings → Privacy & Security and click **Open Anyway**, or run `xattr -dr com.apple.quarantine /Applications/MDM.app`.
3. Install the extension in Chrome, Brave, Arc, or Edge: open `chrome://extensions`, turn on **Developer mode**, click **Load unpacked**, and choose the folder from **MDM → Options → Show Extension Folder**.

MDM downloads its own copy of yt-dlp on first use and keeps it up to date. For the most YouTube qualities, install a JavaScript runtime (`brew install node`). Qualities above 1080p need ffmpeg (`brew install ffmpeg`).

MDM can't download DRM-protected video (Netflix, Disney+, and similar).

## Build from source

Requires Xcode 16 or later on macOS 14 or later.

```sh
swift test                      # engine, resolver, server, and merge tests
./scripts/build-app.sh          # writes dist/MDM.app and dist/MDM.zip
cd Extension/test && npm install
node e2e.mjs                    # extension against a mock app
node capture-e2e.mjs            # browser downloads captured before the Save dialog
```

`Sources/MDMCore` holds the download engine (`PartTransfer`, `SegmentPlanner`), the queue (`DownloadManager`), the yt-dlp bridge (`MediaResolver`, `MediaCatalog`, `StreamJob`), the secure DNS relay (`SecureDNSProxy`), and the local API the extension calls (`LocalServer`, `ExtensionAPI`, described in [docs/local-api.md](docs/local-api.md)). `Sources/MDM` is the SwiftUI app. `Extension` is the Manifest V3 browser extension.

## License

[MIT](LICENSE)
