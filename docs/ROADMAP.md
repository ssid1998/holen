# Roadmap and release gates

This is a working plan, not a commitment that every proposal will ship. Safety gates come before use with real files. See [progress and decisions](PROGRESS_AND_DECISIONS.md) for the status and the static review findings.

## Immediate: finish S4 and protect files

1. Resolve the three release blockers: destination-root enforcement and descriptor-relative creation; the existing-folder approval race and folder identity; torn-tail and unresolved-operation recovery with an explicit user Resolve flow. Add regression tests using temporary folders and injected temporary Trash. Review the remaining symlink, identity, restore/auto-sort and journal findings.
2. Finish S4 preview, move, Undo, settings and Dock integration. Reconcile the full-width inspector mockup with the Swift UI and confirm the intended design before implementation. Decide whether the user-facing `Compressed` label should imply any change to the actual `Archives` destination; do not silently rename folders.
3. Complete **DS-01**, the native Dock Recent Downloads drag-and-drop gate across Finder, Mail and Chrome, with reversible setup and restore and a usable Recent Popover fallback. This is a future explicitly controlled test, not permission to change the live Dock now.
4. Run Phase 4 acceptance with isolated fixtures: file safety and recovery, external and APFS cases, browser/bridge matrix, accessibility and VoiceOver, keyboard navigation, appearance, and installation/upgrade behavior. Record failures and re-test fixes. Verify `.dmg` and `.pkg` flat-file scope and concurrent changes explicitly.
5. Review the in-progress AI pipeline and test independently with varied real-world-like data, without treating synthetic scores as guarantees or enabling unattended AI sorting.

## v1.0: usable, trustworthy public release

- **Onboarding:** explain what Holen does, request access at the moment it is needed, preview existing clutter before any move, explain active-download safeguards and Undo, and make optional browser pairing and Dock integration understandable and reversible. Offer a safe way to skip optional features and revisit settings. Current welcome UI is only a starting point.
- **Motion and polish:** add restrained native transitions that clarify state changes and progress, remain responsive, and respect Reduce Motion. Finish narrow-window, keyboard, VoiceOver, light/dark and accent checks.
- **Reliability:** resolve the safety review; pass Phase 4, DS-01 and live browser gates; finish clear errors, recovery and update behavior. Confirm AI privacy choices and fallback behavior.
- **Launch readiness:** perform domain/trademark clearance for the confirmed Holen name; plan Developer ID signing, notarization and a distributable DMG; evaluate updater, licensing/payment, help and support, website and launch assets. Provider, price and specific launch tools are plans, not proof they are configured or final.

## v1.1 candidates

- Native Safari Web Extension after signing prerequisites and browser verification.
- Torrent support, deferred from v1, with no built-in torrent search in the working baseline. Assess dependencies, safety and UX before selecting an implementation.
- A downloadable compact open MLX model as a contingency for on-device classification where appropriate; evaluate accuracy, hardware, privacy and resource use first.
- Expand the existing custom-rules work into a clearer rules builder and folder templates, including per-domain or per-project routing. Existing UI/code should not be mistaken for a finished v1.1 feature.

## v1.2 and beyond: ideas for evaluation

Multi-folder and external/cloud-drive profiles; scheduled tidy summaries and duplicate-file guard; Raycast, Alfred or Apple Shortcuts actions. Each needs a product decision, safety design and testing before scheduling. Browser-history use is also only an idea and would require an explicit privacy and consent design.
