# holen-torrentd

Process-isolated BitTorrent helper for Holen, implemented against
libtorrent-rasterbar (BSD-3-Clause) and speaking the JSON-lines protocol
used by `HolenCore.SubprocessTorrentEngine` (requests on stdin, one JSON
response/event per line on stdout, nothing on stderr).

## Build

Requires CMake and libtorrent-rasterbar development files
(on this Mac: `brew install cmake libtorrent-rasterbar`).

    cmake -S torrent-helper -B /tmp/holen-torrent-build -DCMAKE_BUILD_TYPE=Release
    cmake --build /tmp/holen-torrent-build --target holen-torrentd

`scripts/build-app.sh` builds it automatically when present, or takes a
prebuilt binary from `$HOLEN_TORRENT_HELPER` / `Helpers/holen-torrentd`.
Bundled runtime libraries (libtorrent, Boost, OpenSSL) are copied into
`Contents/Frameworks` at app-build time by `scripts/bundle-helper-libs.py`.

## Environment

- `HOLEN_TORRENTD_LISTEN` overrides libtorrent's listen interfaces
  (default `0.0.0.0:6881,[::]:6881`). Useful for running a second local
  instance (for example a seeder in tests) with a different port.
