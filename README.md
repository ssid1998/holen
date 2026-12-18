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
| `Sources/Holen` | SwiftUI app: transfers table, inspector, organizer preview, undo, settings, onboarding |
| `Sources/HolenAppSupport` | Organizer model used by the app UI |
| `Sources/HolenCore` | Transfer engine (fork of `rizaardiyanto1412/mdm`), range downloads, local bridge |
| `Sources/HolenOrganizer` | Watcher, safety gate, offline classifier (+ Apple-only AI), mover, undo journal, recent files |
| `Sources/HolenCLI` | Bridge CLI (`get`, `annotate`, `hold`), shipped as `Contents/Helpers/holen` |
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

**Packaging:** `scripts/build-app.sh` defaults to version `1.0.0`, build `1`. Set `HOLEN_VERSION` or `HOLEN_BUILD` to override them. The script emits `Holen.app` and `Holen.zip` in a fresh build directory. Run `scripts/package-dmg.sh <build-dir>` to create a branded `Holen.dmg`, or add `--internal` to name a local test image `Holen-Internal.dmg`. Both names support ad-hoc app builds. Optional `--notarize` requires a Developer ID Application signature and runs notarization, stapling, and Gatekeeper checks.

To build the universal beta bundle and run it in a throwaway folder (the temporary root also holds test support/preferences; this mode disables the local HTTP bridge, so it cannot verify browser pairing or the CLI end to end):

```sh
scratch="$(mktemp -d "${TMPDIR%/}/holen-test.XXXXXX")"
HOLEN_BETA=1 HOLEN_OUTPUT_DIRECTORY="$scratch/build" sh scripts/build-app.sh
mkdir -p "$scratch/test-root"
open -n -a "$scratch/build/Holen Beta.app" --args "--holen-test-root=$scratch/test-root"
```

`--holen-test-root` disables the local bridge. Browser end-to-end scripts in `Extension/test/` need Playwright and a browser; simulated tests are not live browser acceptance.

## Browsers and CLI

- **Extension:** load `Extension/` unpacked from `chrome://extensions`, then pair with the code shown in Holen.
- **CLI:** `Contents/Helpers/holen` supports `get`, `annotate`, and `hold`.
- **Ports:** the bridge listens on `127.0.0.1:47832` with per-client tokens.

`docs/local-api.md` is stale upstream documentation. Read `Sources/HolenCore/LocalServer.swift` instead.

## Status

Core downloads, safety engine, CLI, and browser capture work. Still open before `v1.0`:

- Canonical destination-root enforcement, folder-approval race, and journal recovery fixes.
- Live Dock drag-and-drop, live browser matrix, and VoiceOver acceptance.
- Developer ID signing and notarization.

See [roadmap](docs/ROADMAP.md) and [progress and decisions](docs/PROGRESS_AND_DECISIONS.md).

## Credits

Holen builds on the MIT-licensed download engine credited in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and [LICENSE](LICENSE). Every internal target name, bundle ID, support folder, executable, and protocol identifier uses Holen.
