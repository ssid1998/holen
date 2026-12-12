# Progress, decisions and safety

Snapshot: 12 December 2026. This is a local development record, not a release certification. The shared project brief and plan are the decision sources; this document distinguishes code and prior reports from unfinished work. The working tree may change independently of this snapshot.

## Development history

| Stage | Evidence and progress | Status |
| --- | --- | --- |
| S0 | Local history imports upstream MDM (`dcc9dcf`), then establishes the Stow fork (`b34da6d`, `b23506d`), preserving MIT notices and changing defaults and media handling. | Committed locally. |
| S1 | `68193fb` adds the organizer safety engine, watcher, exclusive mover, JSON Lines Undo journal and recent hardlink store. | Committed locally; subsequent safety work is in progress. |
| S2 | `5a7a4fd` adds deterministic Layer 1 classification, source metadata, sweep planning and recent-link pruning, alongside download-core fixes. | Committed locally; review findings remain open. |
| S3 | `b7411a9` adds bridge authentication and pairing, `StowCLI`, and the Stow Chromium MV3 extension. | Committed locally; later authentication and extension changes are in progress. Live browser acceptance remains open. |
| S4 | The current implementation adds or changes the organizer interface, theme, app branding, settings, preview/Undo, isolated beta packaging, Dock manager and tests. UI and safety work continue. | Incomplete; checkpointed locally. |
| S5 | First-run setup protects existing files and enables automatic AI sorting for new arrivals with an available local model. Cloud automatic sorting requires separate permission. | In progress; real-world accuracy and integration need further validation. |

Before the Holen checkpoint, `main` was six commits ahead of the locally stored `origin/main` reference, with additional changes in the working tree. This comparison was not a fresh remote check. Internal target names, bundle ID, CLI, support folders and protocol identifiers still use `Stow`/`stow` pending a later migration.

## Safety work in progress

The shared plan records changes for scoped bridge tokens, folder approvals, move fingerprint checks and recovery, preserving recent last copies by using Trash, excluding restored files from automatic sorting after restart, and preview without metadata writes. Code and tests exist for these areas, but they do not prove all races are resolved. Auto-sort pauses on move failure or unresolved journal recovery. Verify against the current tree and run isolated regression tests before relying on any fix.

The static review at `/Users/sid/OpenBot/Shared/whisk/architecture/SAFETY_REVIEW_2026-12-12.md` examined the then-current uncommitted tree. It found no confirmed silent loss on its main happy path, but explicitly identified these **release blockers**:

1. **Destination boundary:** the mover accepts arbitrary destination paths and can follow symlinked ancestors. Enforce a canonical watched-root boundary and sanitized single folder name, creating the folder with `mkdirat` on a verified parent descriptor.
2. **Folder approval race:** a folder appearing between existence check and creation can be marked managed without approval. Use `mkdirat` / `EEXIST`, inspect the opened folder and track Stow-owned folder identity by volume and inode; treat the extended attribute as a hint.
3. **Recovery dead ends:** a torn last journal line or an unresolvable pending move/restore can pause sorting without a user resolution path. Safely handle an incomplete final line and provide an explicit Resolve flow showing both paths; do not silently resolve uncertain files.

Other review findings: restore from a symlinked watched root and detect a recreated parent; consider an explicit mtime-relaxed restore only when identity matches; evaluate approval using the opened folder descriptor; prevent restore racing auto-sort by setting busy state. Lower-priority items include retaining the location after failed rollback, journal pruning/performance, the product trade-off when a last remaining recent link is moved to Trash, and keeping in-memory approval injection test-only. Add the review's temporary-folder reproductions before release. Some proposals are design directions, not implemented fixes.

## Confirmed decisions and current experiments

- **Identity:** Holen is the confirmed sentence-case product name; Stow was the prior name and Whisk the working codename. A Stash rename was cancelled. Fetch was tried in a separate preview; other explored wordmarks included snag, hall, crate, tuck and cairn. Domain and trademark clearance remain open.
- **Look and feel:** neutral light/dark surfaces, restrained accent and download-manager layout. Amber is default, with Cobalt and Spruce Teal options. The symmetric Needle Down Burst mark and Schoolbell sentence-case Holen wordmark are in the current UI. Recent iterations include the six-tooth Runeicons Settings gear, circular Search, accent-filled Add, capsule toolbar and selection shapes, `Compressed` and `Clear` labels, aligned Transfers/header, and the 72-point footer. The user later requested capsule shapes, so older no-pill wording in the brief predates that iteration. The actual sorting folder remains `Archives`.
- **Inspector mockup:** a full-width segmented bar with centered stats was explored in the shared design preview. The shared plan lists implementation as next work; the mockup should not be represented as already shipped or as a final design approval.
- **Organizer baseline:** preview existing clutter, leave existing user-created subfolders alone unless specifically approved, skip active/incomplete downloads, allow Undo, and use deterministic offline Layer 1 by default. The plan records browser-evidence cooldown of 5 seconds and unevidenced script/agent cooldown of 120 seconds as working assumptions, subject to acceptance testing.
- **Dock:** a native Recent Downloads stack is the intended direction, conditional on the DS-01 live drag-and-drop gate and clean restoration; use the app's Recent Popover as fallback if needed. No live Dock preference testing is authorized by this documentation task.
- **AI:** Apple’s on-device model is enabled by default when available. Ollama and an explicitly selected cloud provider are alternatives. Holen uses offline rules when the chosen model cannot help. Direct model downloads still need a runner. Synthetic evaluations in the shared plan are exploratory.
- **Distribution:** direct signed and notarized distribution and commercial launch are future work. Pricing, payment provider, updater and launch assets need final confirmation and implementation.

## Latest beta and verification record

The `beta-20261212-holen-align2/Holen Beta.app` build was opened with a temporary test root to inspect its adjusted wordmark. It is an ad-hoc-signed development build, not a release.

## Verification record and gaps

The shared plan reports prior Swift test runs, simulated extension handoff checks and isolated UI/download experiments. Those are historical results from specific builds, not a current full test run or release acceptance. The 12 December static review was read-only; it is not an independent retest of later changes. Live browser coverage, Dock drag-and-drop, accessibility, AI robustness and signed distribution are outstanding. No test counts are asserted here without a fresh run.

Shared references: `/Users/sid/OpenBot/Shared/whisk/PROJECT_BRIEF.md`, `/Users/sid/OpenBot/Shared/whisk/PROJECT_PLAN.md`, and the safety review above. These paths are local project records, not files contained in this repository. See [ROADMAP.md](ROADMAP.md) for gates and future proposals.
