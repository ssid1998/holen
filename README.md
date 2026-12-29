<p align="center">
  <img src="assets/icon.png" width="104" alt="Holen app icon">
</p>

<h1 align="center">Holen</h1>

<p align="center"><strong>A local-first macOS download manager that pulls files fast, organizes Downloads safely, and keeps Undo one click away.</strong><br>
macOS 14+ · SwiftUI · Chromium MV3 extension · Offline rules + optional Apple Intelligence · MIT</p>

<p align="center">
  <img src="assets/holen-dark.png" width="840" alt="Holen main window in dark mode showing active and completed downloads with the 8-segment progress inspector">
  <br>
  <sub>Holen Beta (dark mode) showing active multi-connection transfers, source/folder routing, and the 8-segment inspector.</sub>
</p>

> **Development build.** Not yet Developer ID signed, notarized, or release-certified. Use isolated test folders until the remaining safety gates in [docs/ROADMAP.md](docs/ROADMAP.md) pass.

---

## Highlights

- **Fast multi-connection downloads:** Range-based HTTP/S transfer engine (`HolenCore`) with pause, resume, speed limits, retry handling, and an 8-segment live progress inspector.
- **Offline-first sorting rules:** Deterministic Layer 1 routing by file type, filename, and browser source (`Documents`, `Images`, `Installers`, `Archives`, and synced sidebar folder counts). No account, no telemetry.
- **Optional on-device AI sorting:** Uses Apple Intelligence on supported Macs when enabled. Never silently falls back to cloud APIs; offline Layer 1 rules always apply otherwise.
- **Previewed, undoable Folder Tidy:** `TidyPreviewSheet` lets you review existing folders and subfolders before anything moves, with **Allow all** approvals, clean folder labels, canonical-folder protection, collapsed skipped items, and full directory restore support.
- **Reboot-safe auto-sort + Undo journal:** Every move is recorded in a JSON Lines Undo log (`ExclusiveMover`) with restore support that keeps restored files from being immediately re-sorted after restart.
- **Recent Downloads at a glance:** Menu-bar **Recent Downloads** popover plus optional Dock stack backed by APFS hardlinks (zero duplicate disk space).
- **Browser capture & CLI:** Manifest V3 extension for Chrome, Brave, Dia, and Arc (paired with a one-time code), plus the bundled `holen` CLI (`get`, `annotate`, `hold`).

<p align="center">
  <img src="assets/holen-progress.png" width="520" alt="Holen active download pop-up showing transfer speed, progress bar, downloaded size, and time left">
  <br>
  <sub>In-progress transfer pop-up with live speed, remaining time, and resume status.</sub>
</p>

---

## Architecture

<p align="center">
  <img src="assets/architecture.png" width="880" alt="How Holen works: Sources feed the Holen App over a local bridge; HolenOrganizer runs SafetyGate, offline rules, optional Apple Intelligence, and FolderTidy; ExclusiveMover moves files into Downloads subfolders with JSONL Undo logging">
</p>

| Layer | Target / Path | Responsibility |
| --- | --- | --- |
| **Desktop App** | `Sources/Holen` | SwiftUI interface: transfers table, inspector, merged sidebar `Folders` list, `TidyPreviewSheet`, menu-bar Recent Downloads popover, onboarding, settings & clean uninstall flow |
| **App Support** | `Sources/HolenAppSupport` | Organizer state, folder counts, and view models shared across the UI |
| **Transfer Engine** | `Sources/HolenCore` | Multi-connection HTTP/S engine, range downloads, persistence, and authenticated local bridge (`127.0.0.1:47832`) |
| **Organizer & Safety** | `Sources/HolenOrganizer` | Watcher, `SafetyGate` cool-down, Layer 1 classifier (+ optional Apple Intelligence), `FolderTidy` engine, `ExclusiveMover`, JSONL Undo journal, and recent-file hardlink store |
| **CLI Helper** | `Sources/HolenCLI` | Local bridge CLI (`get`, `annotate`, `hold`), bundled at `Contents/Helpers/holen` |
| **Browser Extension** | `Extension/` | Chromium MV3 extension (Chrome, Brave, Dia, Arc) with one-time pairing and clean uninstall registry support |
| **Tests & Tooling** | `Tests/`, `scripts/` | Isolated transfer, bridge, Dock, safety-stress, and `FolderTidy` tests; universal `.app`, `.zip`, and `.dmg` packagers |

---

## Safety Model

- **Partial downloads stay untouched:** `.crdownload`, `.part`, and `.download` files are ignored by `SafetyGate` until downloads finish and cool down.
- **Canonical & existing folder protection:** `FolderTidy` never falls back silently to an unintended folder and protects canonical destination folders and existing user folders until you approve them in `TidyPreviewSheet`.
- **Unpack-shell Undo:** Directory tidy keeps the unpack shell intact for Undo so directory restores put files back reliably.
- **Clean local bridge:** `127.0.0.1:47832` requires per-client authentication tokens. Read `Sources/HolenCore/LocalServer.swift` for the current protocol (`docs/local-api.md` is stale upstream reference material).

---

## Build & Test

Requires **macOS 14+**, Xcode Command Line Tools, **Swift 5.10+**, and **Node.js**. Zero third-party Swift packages.

```sh
swift test
node Extension/test/handoff.test.mjs
```

### Package the app bundle & DMG

`scripts/build-app.sh` defaults to version `1.0.0`, build `1` (override with `HOLEN_VERSION` / `HOLEN_BUILD`) and emits `Holen.app` and `Holen.zip`.

```sh
# Universal beta bundle in a throwaway test root (disables local bridge for isolated UI testing)
scratch="$(mktemp -d "${TMPDIR%/}/holen-test.XXXXXX")"
HOLEN_BETA=1 HOLEN_OUTPUT_DIRECTORY="$scratch/build" sh scripts/build-app.sh
mkdir -p "$scratch/test-root"
open -n -a "$scratch/build/Holen Beta.app" --args "--holen-test-root=$scratch/test-root"

# Optional branded DMG (use --internal for Holen-Internal.dmg; --notarize requires Developer ID)
sh scripts/package-dmg.sh "$scratch/build"
```

### Browser extension & CLI

- **Extension:** Open `chrome://extensions` → Developer Mode → **Load unpacked** → select `Extension/`, then pair with the one-time code displayed in Holen.
- **CLI:** `Contents/Helpers/holen` supports `get`, `annotate`, and `hold` against `127.0.0.1:47832`.

---

## Status & Roadmap

Working in development builds: multi-connection HTTP/S transfers, Layer 1 offline sorting, `FolderTidy` preview & Undo, menu-bar Recent Downloads popover, reboot-safe auto-sort, onboarding, settings/uninstall cleanup, CLI, and MV3 browser extension capture.

Open before `v1.0` public release (tracked in [docs/ROADMAP.md](docs/ROADMAP.md) and [docs/PROGRESS_AND_DECISIONS.md](docs/PROGRESS_AND_DECISIONS.md)):
- Remaining static safety-review hardening (canonical descriptor-relative destination checks, folder-approval race, torn-tail recovery UI).
- Live Dock drag-and-drop gate (**DS-01**), live browser matrix, and VoiceOver acceptance.
- Developer ID signing and notarization.

---

## Credits & License

Built as a MIT-licensed fork/evolution of the download engine credited in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and [LICENSE](LICENSE). All internal targets, bundle IDs, support paths, CLI names, and protocol identifiers use **Holen**.
