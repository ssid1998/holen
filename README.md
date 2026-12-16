<p align="center">
  <img src="assets/icon.png" width="104" alt="Holen app icon">
</p>

<h1 align="center">Holen</h1>

<p align="center"><strong>A macOS download manager that pulls files fast and sorts them into folders.</strong><br>
macOS 14 and later · Chromium extension · offline rules · optional on-device AI · MIT</p>

---

<p align="center">
  <img src="assets/holen-dark.png" width="820" alt="Holen window in dark appearance showing seven downloads: two actively downloading with progress, transfer rate, and time left, five complete, and the selected download's live details">
  <br>
  <sub>Holen Beta, dark appearance, with downloads in progress.</sub>
</p>

<p align="center">
  <img src="assets/holen-progress.png" width="520" alt="Holen in-progress pop-up in dark appearance showing a download receiving data at 12.8 MB/s, with downloaded size, time left, and resume capability">
  <br>
  <sub>Holen Beta, in-progress pop-up.</sub>
</p>

> **Development build.** Not signed, notarized, or release-ready. Do not point it at your real `~/Downloads` until the gates in [docs/ROADMAP.md](docs/ROADMAP.md) pass.

## What it does

- **Downloads in parallel.** Multi-connection HTTP/S with pause, resume, speed limits, and a per-download inspector.
- **Sorts offline first.** Rules route new files by type, filename, and source. No account, no telemetry.
- **Uses AI only when asked.** Apple Intelligence on supported Macs is the only AI sorter (v1 freeze); offline Layer 1 rules apply otherwise. Never a silent cloud fallback. Existing files stay in place until you confirm a Tidy preview.
- **Leaves existing files alone.** Partial downloads and existing folders stay untouched until you preview and approve.
- **Reviews and recovers moves.** Moves are journaled for Undo, but recovery has unresolved edge cases and is not a release guarantee yet.
- **Captures browser downloads.** Extension for Chrome, Brave, Dia, and Arc, paired with a one-time code.

## How it works

<p align="center">
  <img src="assets/architecture.png" width="880" alt="Sources feed the Holen app over a local bridge; the organizer applies offline rules and optional local AI, then moves files into Downloads subfolders with undo">
</p>

Sources send files to the app. The organizer waits for each transfer to finish, classifies it, moves it, and records the move. Partial downloads and existing folders are never touched without a preview.

## Layout

| Path | What it is |
| --- | --- |
| `Sources/Stow` | SwiftUI app: transfers table, inspector, organizer preview, undo, settings, onboarding |
| `Sources/StowAppSupport` | Organizer model used by the app UI |
| `Sources/MDMCore` | Transfer engine (fork of `rizaardiyanto1412/mdm`), range downloads, local bridge |
| `Sources/StowOrganizer` | Watcher, safety gate, offline classifier (+ Apple-only AI), mover, undo journal, recent files |
| `Sources/StowCLI` | Bridge CLI (`get`, `annotate`, `hold`), shipped as `Contents/Helpers/stow` |
| `Extension` | Manifest V3 extension for Chrome, Brave, Dia, Arc, and WebKit browsers such as Search |
| `scripts/` | Universal app packager (`Holen.zip`), DMG packager, icon generator |
| `Tests/` | Isolated transfer, bridge, Dock, and temporary-folder safety tests |
| `docs/` | Roadmap, decisions, safety reports |

## Build and test

Requires macOS 14+, Xcode command-line tools, Swift 5.10+, and Node.js. No third-party Swift packages.

```sh
swift test
node Extension/test/handoff.test.mjs
```

**Packaging (v1.0.0 freeze):** `scripts/build-app.sh` defaults to version `1.0.0`, build `1` (override only with explicit `HOLEN_VERSION`/`HOLEN_BUILD`) and emits `Holen.app` + `Holen.zip` (the legacy `Stow.zip` name is retired). `scripts/package-dmg.sh <build-dir> --internal` makes a local-only `Holen-Internal.dmg` from an ad-hoc build for internal testing; with no flag it makes public `Holen.dmg` and refuses anything without a Developer ID Application signature. Public distribution additionally requires notarization, stapling and clean-install checks — do not publish ad-hoc or `--internal` builds. The script refuses to overwrite an existing output directory.

To build the universal beta bundle and run it in a throwaway folder (the temporary root also holds test support/preferences; this mode disables the local HTTP bridge, so it cannot verify browser pairing or the CLI end to end):

```sh
scratch="$(mktemp -d "${TMPDIR%/}/stow-test.XXXXXX")"
STOW_BETA=1 STOW_OUTPUT_DIRECTORY="$scratch/build" sh scripts/build-app.sh
mkdir -p "$scratch/test-root"
open -n -a "$scratch/build/Holen Beta.app" --args "--stow-test-root=$scratch/test-root"
```

`--stow-test-root` disables the local bridge. Browser end-to-end scripts in `Extension/test/` need Playwright and a browser; simulated tests are not live browser acceptance.

## Browsers and CLI

- **Extension:** load `Extension/` unpacked from `chrome://extensions`, then pair with the code shown in Holen.
- **CLI:** `Contents/Helpers/stow` supports `get`, `annotate`, and `hold`.
- **Ports:** the bridge listens on `127.0.0.1:47832` with per-client tokens.

`docs/local-api.md` is stale upstream documentation. Read `Sources/MDMCore/LocalServer.swift` instead.

## Status

Core downloads, safety engine, CLI, and browser capture work. Still open before `v1.0`:

- Canonical destination-root enforcement, folder-approval race, and journal recovery fixes.
- Live Dock drag-and-drop, live browser matrix, and VoiceOver acceptance.
- Developer ID signing and notarization.

See [roadmap](docs/ROADMAP.md) and [progress and decisions](docs/PROGRESS_AND_DECISIONS.md).

## Credits

Holen is a fork of [rizaardiyanto1412/mdm](https://github.com/rizaardiyanto1412/mdm) under the [MIT License](LICENSE). Internal target names, bundle IDs, and the `stow` CLI keep their upstream identifiers.
