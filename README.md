<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/hero-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/hero-light.png">
    <img src="assets/hero-light.png" width="820" alt="Holen — Your Downloads folder, sorted before you look. macOS 14 and later · optional on-device AI · one-click Undo · source available">
  </picture>
</p>

<p align="center">
  <strong>A macOS download manager and Downloads organizer that pulls files fast and sorts them safely.</strong><br>
  Multi-connection HTTP/S · Browser extension · Offline rules · Optional AI · 1-click Undo
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-1f1f1f?style=flat-square&logo=apple&logoColor=white" alt="macOS 14 and later">
  <img src="https://img.shields.io/badge/Swift-5.10%2B-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.10 and later">
  <img src="https://img.shields.io/badge/license-MIT-green?style=flat-square" alt="MIT License">
  <img src="https://img.shields.io/badge/status-beta%20build-amber?style=flat-square" alt="Status: beta build">
</p>

---

<p align="center">
  <img src="assets/holen-dark.png" width="820" alt="Holen main window showing the Transfers, By Type, and Organizer sidebar, monochrome toolbar, and bottom inspector">
  <br>
  <sub>Holen Beta window (dark appearance, Amber accent). Active development build — not release-ready yet.</sub>
</p>

> **Development only:** S4 UI and file-safety work is still in progress. Holen is not signed, notarized, or release-ready yet. Do **not** run development or beta builds against your real `~/Downloads` or live Dock preferences until the safety and acceptance gates in [docs/ROADMAP.md](docs/ROADMAP.md) pass.

## At a glance

| | | |
| :--- | :--- | :--- |
| ⚡️ **Fast downloads** | Multi-connection HTTP/S with pause, resume, speed limits, and an 8-segment inspector | |
| 🗂️ **Sorted, safely** | Offline Layer 1 rules first; files move only after downloads finish and checks pass | |
| 🤖 **On-device AI (optional)** | Apple Foundation Models, local models, Ollama, or explicit cloud/BYOK — never silent fallback | |
| ↩️ **Undo everything** | Every move is logged; one click restores files to Downloads | |
| 🌐 **Browser capture** | Chrome, Brave, Dia, and Arc extension with one-time pairing | |
| 🔒 **Private by default** | Sorting runs on your Mac; no telemetry, no account | |

## What it does

- **Downloads at full speed.** Splits HTTP/HTTPS transfers across multiple connections with pause, resume, speed limits, and an 8-segment bottom inspector.
- **Sorts offline first.** Deterministic Layer 1 rules route new arrivals using file extensions, filename patterns, and download metadata without calling an AI service.
- **Keeps AI optional.** Layer 2 category suggestions are opt-in (Apple on-device Foundation Models where available, local Ollama, or explicit cloud/BYOK) with no silent local-to-cloud fallback.
- **Protects existing files.** Active `.crdownload` / `.part` / `.download` transfers and existing subfolders stay untouched unless you explicitly preview and approve a Tidy sweep.
- **Records every move.** Moves are logged to a JSON Lines Undo journal (`Undo Log` and 1-click restore), with unresolved recovery and filesystem edge cases still under active hardening.

## How it works

<p align="center">
  <img src="assets/architecture.png" width="880" alt="Holen architecture: Browser extension and CLI connect over 127.0.0.1:47832 to the Holen Mac app (SwiftUI + MDMCore), which hands saved files to StowOrganizer (SafetyGate, Layer 1 rules, optional local AI, ExclusiveMover + Undo) into sorted subfolders">
</p>

The SwiftUI Mac app (`Stow` target) and `MDMCore` transfer engine handle downloads and the local bridge; `StowOrganizer` watches incoming arrivals, waits out cool-down and stability checks, classifies locally, and moves finished files while recording each step in the Undo journal.

## Layout

| Path | What it is |
| --- | --- |
| `Sources/Stow` | SwiftUI/AppKit app (`Stow` target, `StowApp` entry point): table, 8-segment inspector, organizer preview, Undo, settings, onboarding, and menu-bar popover |
| `Sources/MDMCore` | Inherited transfer engine (`rizaardiyanto1412/mdm` fork), multi-connection range downloads, optional media tools (off by default), and `LocalServer` |
| `Sources/StowOrganizer` | Watcher, `SafetyGate`, deterministic `Layer1Classifier`, `SweepPlan`, `ExclusiveMover`, `UndoJournal`, recent-files hardlink store, and in-progress AI/Dock components |
| `Sources/StowCLI` | Local bridge CLI (`get`, `annotate`, `hold`), packaged inside the app bundle as `Contents/Helpers/stow` |
| `Extension` | Manifest V3 Chromium extension (Chrome, Brave, Dia, Arc) with one-time pairing, download capture, context menu, and optional media overlay |
| `scripts/` | Universal (`arm64` + `x86_64`) app packager (`scripts/build-app.sh`), icon generator, and ad-hoc signing helper |
| `Tests/` | `MDMCoreTests` and `StowOrganizerTests` isolated transfer, bridge, Dock plist, and temporary-folder safety tests |
| `docs/` | Roadmap, progress/decisions, safety findings, and inherited upstream notes |

## Branches

| Branch | Focus |
| --- | --- |
| `main` | Core download manager, safety engine, local bridge/CLI, 72 pt 8-segment inspector, and documentation |
| `feat/onboarding-ai-defaults` | 4-step onboarding, baseline folder guard, Direct Local Model (`llama.cpp`) engine, weight-bumped Amber extension icons, and de-duplicated sidebar `Folders` |
| `feat/torrents` | Early `v1.1` Torrent UI, staging isolation, and engine IPC scaffolding (Transfer helper daemon deferred to `v1.1`) |

## Build and isolated test

**Requirements:** macOS 14+, Xcode command-line tools, Swift 5.10+ (zero third-party Swift package dependencies), and Node.js for extension tests. Apple Foundation Models require macOS 26+ hardware/OS support.

To package a universal (`arm64` + `x86_64`) ad-hoc signed beta bundle and launch it safely inside an isolated temporary root (note: `--stow-test-root` disables the loopback HTTP bridge):

```sh
scratch="$(mktemp -d "${TMPDIR%/}/stow-test.XXXXXX")"
STOW_BETA=1 STOW_OUTPUT_DIRECTORY="$scratch/build" sh scripts/build-app.sh
mkdir -p "$scratch/test-root"
open -n -a "$scratch/build/Holen Beta.app" --args "--stow-test-root=$scratch/test-root"
```

To inspect the CLI or run the isolated Swift and extension test suites (use only temporary folders and synthetic fixtures):

```sh
swift run StowCLI --help
swift test
node Extension/test/handoff.test.mjs
```

Browser E2E scripts under `Extension/test/` have separate Playwright and browser prerequisites; simulated handoff tests do not establish live browser acceptance.

## Connecting browsers and CLI

- **Chromium extension (`Extension/`):** Load unpacked in Chrome, Brave, Dia, or Arc via `chrome://extensions` (Developer mode), then pair with the one-time code shown in Holen. The extension talks to `LocalServer` on `127.0.0.1:47832` with per-client scoped tokens. See [Extension/README.md](Extension/README.md).
- **`stow` CLI (`Contents/Helpers/stow`):** Supports `get`, `annotate`, and `hold` against the local bridge.

> **`docs/local-api.md` is stale upstream MDM documentation:** its port, auth, and route paths do not match Holen's current bridge. Inspect `Sources/MDMCore/LocalServer.swift` instead.

## Status

S0–S3 are complete in history; S4 UI, safety hardening, and S5 optional AI work are in progress across `main` and the feature branches. A static safety review identified three release blockers (canonical destination-root enforcement with `mkdirat`, existing-folder approval race, and torn-tail/unresolved journal recovery flow) plus additional edge cases. Live Dock `Recent Downloads` drag-and-drop (`DS-01`), live multi-browser matrix, accessibility/VoiceOver acceptance, and Developer ID signing/notarization remain open before `v1.0`.

- [Progress, decisions, and safety review](docs/PROGRESS_AND_DECISIONS.md)
- [Roadmap and release gates](docs/ROADMAP.md)
- [MIT License](LICENSE) and [third-party notices](THIRD_PARTY_NOTICES.md)

Holen is a fork of [rizaardiyanto1412/mdm](https://github.com/rizaardiyanto1412/mdm). Holen is the confirmed product name; internal Swift target names, bundle IDs, support directories, and the `stow` CLI keep their existing identifiers pending a later compatibility migration.
