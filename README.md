# Holen

Holen is a work-in-progress macOS download manager and Downloads organizer. It combines a native transfer manager with a file organizer that is intended to preview and safely sort files, and provide an Undo history. It is a fork of [rizaardiyanto1412/mdm](https://github.com/rizaardiyanto1412/mdm), whose download engine and original app and extension scaffold are credited in [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

> **Development only:** S4 UI and safety work is in progress. This app is not a signed, notarized or release-ready product. Do **not** run the current development or beta builds against your real `~/Downloads` or live Dock preferences. Use isolated temporary folders and test data until the safety and acceptance gates in [the roadmap](docs/ROADMAP.md) pass.

## Product principles

- **Offline first:** deterministic Layer 1 rules use file type and available source metadata without an AI service.
- **Sorting** uses offline rules. Apple Intelligence can help on supported Macs. You can turn it off in Settings. Existing files stay in place until you confirm a Tidy preview.
- **Review and recover:** existing clutter should be previewed before a sweep; the organizer records moves in an Undo journal. Undo is designed to be reversible but has unresolved recovery and filesystem edge cases, so it is not a release guarantee yet.
- **Protect user files:** active or incomplete downloads and existing user-created folders require special handling. Explicit approval, safe failure and preserving data take priority over automatic sorting.

## Components

| Component | Location | Role |
| --- | --- | --- |
| Holen app | `Sources/Stow` | SwiftUI/AppKit interface, transfer table and details, organizer preview and Undo, settings, onboarding and menu-bar popover. The Swift package executable target is `Stow`; its app entry point is `StowApp`. |
| MDMCore | `Sources/MDMCore` | Inherited download engine, segmented transfers, media support, metadata and local server. Optional media tooling is off by default. |
| StowOrganizer | `Sources/StowOrganizer` | Watcher, safety gate, deterministic classification, sweep planning, move and Undo journal, recent-file store and in-progress AI/Dock components. |
| StowCLI | `Sources/StowCLI`, `Sources/MDMCore/StowCLIClient.swift` | Local bridge client with `get`, `annotate` and `hold` commands; packaged as `Contents/Helpers/stow`. |
| LocalServer | `Sources/MDMCore/LocalServer.swift` | Loopback HTTP bridge on `127.0.0.1:47832`, with client authentication and one-time extension pairing. It is disabled in isolated test-root mode. |
| Chromium extension | `Extension` | Manifest V3 extension with download capture, pairing, context menu and optional media overlay. Browser integration still needs the live acceptance matrix. |

The package declares macOS 14 or later and Swift tools 5.10, with no third-party Swift package dependencies. Apple Foundation Models availability has additional OS and device requirements. [Extension/README.md](Extension/README.md) describes the extension. **`docs/local-api.md` is inherited MDM documentation and is stale:** its port, authentication and routes must not be used as the current Holen API specification; inspect `LocalServer.swift` until it is rewritten.

## Build and isolated testing

Requires macOS, Xcode command-line tools and a Swift toolchain capable of building this package. The app packaging script builds both arm64 and x86_64, makes an icon and ad-hoc signs the bundle. This is not Developer ID signing or notarization. The script refuses to overwrite an existing output directory.

**Packaging (v1.0.0 freeze):** `scripts/build-app.sh` defaults to version `1.0.0`, build `1` (override only with explicit `HOLEN_VERSION`/`HOLEN_BUILD`) and emits `Holen.app` + `Holen.zip` (the legacy `Stow.zip` name is retired). `scripts/package-dmg.sh <build-dir> --internal` makes a local-only `Holen-Internal.dmg` from an ad-hoc build for internal testing; with no flag it makes public `Holen.dmg` and refuses anything without a Developer ID Application signature. Public distribution additionally requires notarization, stapling and clean-install checks — do not publish ad-hoc or `--internal` builds.

Run the following from the repository root. The temporary root is also used for the app's test support folder and preferences; beta downloads go to its own test Inbox. This mode disables the local HTTP bridge, so it cannot verify browser pairing or the CLI end to end.

```sh
scratch="$(mktemp -d "${TMPDIR%/}/stow-test.XXXXXX")"
STOW_BETA=1 STOW_OUTPUT_DIRECTORY="$scratch/build" sh scripts/build-app.sh
mkdir -p "$scratch/test-root"
open -n -a "$scratch/build/Holen Beta.app" --args "--stow-test-root=$scratch/test-root"
```

Use only synthetic files and an injected temporary Trash and preference domain for file-safety and Dock tests. Do not select real user folders or change the real Dock. To inspect the available CLI options without performing a transfer:

```sh
swift run StowCLI --help
```

Swift test targets are `MDMCoreTests` and `StowOrganizerTests`. Their tests include temporary-folder safety and isolated Dock cases; opt-in live AI and Node loopback tests are gated by environment variables. Run tests only after reviewing their scope and environment:

```sh
swift test
node Extension/test/handoff.test.mjs
```

The browser E2E scripts under `Extension/test/` have separate Playwright and browser requirements; a passing simulated handoff does not establish live browser support. No test count is claimed as current by this document. Historical checks and limitations are in [progress and decisions](docs/PROGRESS_AND_DECISIONS.md).

## Current status and further reading

S0–S3 are in local history; S4 and subsequent safety/AI work are in progress and are being checkpointed locally. A static safety review identified three release blockers and additional findings. Existing test results cover specific scenarios, not every filesystem race. Signed distribution, live Dock drag-and-drop, browser matrix and accessibility acceptance remain open.

- [Progress, decisions and safety review](docs/PROGRESS_AND_DECISIONS.md)
- [Immediate work and version roadmap](docs/ROADMAP.md)
- [License](LICENSE) and [third-party notices](THIRD_PARTY_NOTICES.md)

Holen is the confirmed product name. Fetch was tried in a separate preview; the Stash rename was cancelled. Domain and trademark clearance remain open. Internal Swift targets, bundle identifiers, support folders and the `stow` CLI and protocol retain their existing names pending a later compatibility migration.

The latest isolated visual beta is `beta-20261212-holen-align2/Holen Beta.app` under the shared project builds folder; it is not release-ready.
