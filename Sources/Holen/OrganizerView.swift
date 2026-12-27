import AppKit
import HolenCore
import HolenAppSupport
import HolenOrganizer
import SwiftUI

struct TidyPreviewSheet: View {
    @Environment(OrganizerModel.self) private var organizer
    @Environment(DownloadManager.self) private var manager
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @AppStorage(HolenAccentOption.defaultsKey) private var accentOption = HolenAccentOption.amber.rawValue
    @State private var approved: Set<URL> = []
    @State private var selectedRoot: URL?
    @State private var showSkippedFiles = false
    @State private var triageFolders: [String] = []
    @State private var triageChoice: [URL: String] = [:]
    @State private var triageSaveRule: Set<URL> = []
    @State private var triageMessage: [URL: String] = [:]

    private var activeRoot: URL { selectedRoot ?? manager.downloadDirectory }
    private var accent: HolenAccentOption { HolenAccentOption(rawValue: accentOption) ?? .amber }

    private var mergedUnapprovedFolders: [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        for url in (organizer.plan?.unapprovedExistingFolders ?? []) + organizer.unapprovedFolderDestinations {
            let key = url.standardizedFileURL.path.lowercased()
            if seen.insert(key).inserted {
                result.append(url)
            }
        }
        return result.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    var body: some View {
        let items = organizer.plan?.items ?? []
        let includedItems = organizer.plan?.includedItems ?? []
        let folderItems = organizer.folderPlan?.items ?? []
        let actionableFolders = organizer.folderPlan?.actionableItems ?? []
        // Preview must not promise moves Apply will skip: an included item
        // whose existing destination folder is not yet approved is only
        // ready once its folder toggle below is on.
        let mergedUnapproved = mergedUnapprovedFolders
        let unapprovedKeys = Set(mergedUnapproved.map { $0.standardizedFileURL.path.lowercased() })
        let approvedKeys = Set(approved.map { $0.standardizedFileURL.path.lowercased() })
        let readyFileCount = includedItems.filter { !$0.requiresFolderApproval || approvedKeys.contains($0.destinationDirectory.standardizedFileURL.path.lowercased()) }.count
        let readyFolderCount = actionableFolders.filter { folder in
            guard folder.selectedAction == .moveIntact else { return true }
            let destKey = folder.destinationDirectory.standardizedFileURL.path.lowercased()
            return !unapprovedKeys.contains(destKey) || approvedKeys.contains(destKey)
        }.count
        let readyCount = readyFileCount + readyFolderCount
        let awaitingApprovalCount = (includedItems.count - readyFileCount) + (actionableFolders.count - readyFolderCount)
        let excludedCount = items.count - includedItems.count
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Preview Tidy").font(Theme.sheetHeading)
                Text("\(readyFileCount) file\(readyFileCount == 1 ? "" : "s") and \(readyFolderCount) folder\(readyFolderCount == 1 ? "" : "s") in \(activeRoot.lastPathComponent) ready to tidy\(awaitingApprovalCount > 0 ? " · \(awaitingApprovalCount) waiting for folder approval below" : "")")
                    .font(Theme.captionFont).foregroundStyle(.secondary)
            }
            if organizer.watchDesktop {
                Picker("Folder", selection: Binding(
                    get: { activeRoot },
                    set: { next in selectedRoot = next; approved = []; Task { await organizer.preview(next) } }
                )) {
                    ForEach(organizer.watchedRoots(for: manager), id: \.self) { root in
                        Text(root.lastPathComponent).tag(root)
                    }
                }
                .pickerStyle(.segmented)
            }
            if organizer.busy { ProgressView("Checking files…").frame(maxWidth: .infinity, minHeight: 180) }
            else if let plan = organizer.plan {
                if plan.items.isEmpty && folderItems.isEmpty {
                    Text("No files or folders are ready to move.").frame(maxWidth: .infinity, maxHeight: 120)
                } else {
                    if !plan.items.isEmpty {
                        List(plan.items) { item in
                            HStack(spacing: 8) {
                                Toggle("", isOn: Binding(get: { organizer.plan?.items.first(where: { $0.id == item.id })?.isIncluded ?? false }, set: { organizer.include(item.id, $0) }))
                                    .labelsHidden().accessibilityLabel("Move \(item.sourceURL.lastPathComponent)")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.sourceURL.lastPathComponent).font(Theme.filenameFont).lineLimit(1).truncationMode(.middle)
                                    Text([item.whyLine.isEmpty ? item.reason : item.whyLine, item.sourceApp].compactMap { $0 }.joined(separator: " · "))
                                        .font(Theme.captionFont).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text("→ \(item.destinationFolderName)\(item.requiresFolderApproval && !approvedKeys.contains(item.destinationDirectory.standardizedFileURL.path.lowercased()) ? " · needs folder approval" : "")").font(Theme.bodyFont).foregroundStyle(.secondary)
                            }
                        }.frame(minHeight: folderItems.isEmpty ? 180 : 120)
                    }
                    if !folderItems.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Existing folders (\(folderItems.count))").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            List(folderItems) { folder in
                                let liveFolder = organizer.folderPlan?.items.first(where: { $0.id == folder.id }) ?? folder
                                let destKey = liveFolder.destinationDirectory.standardizedFileURL.path.lowercased()
                                let needsApproval = liveFolder.selectedAction == .moveIntact && unapprovedKeys.contains(destKey) && !approvedKeys.contains(destKey)
                                HStack(spacing: 8) {
                                    Toggle("", isOn: Binding(
                                        get: { liveFolder.isIncluded },
                                        set: { organizer.setFolderIncluded(folder.id, $0) }
                                    ))
                                    .labelsHidden()
                                    .disabled(folder.isActionLocked)
                                    .accessibilityLabel("Tidy folder \(folder.folderName)")
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(folder.folderName) (\(folder.fileCount))").font(Theme.filenameFont).lineLimit(1).truncationMode(.middle)
                                        Text(folder.reason).font(Theme.captionFont).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    if folder.isActionLocked {
                                        Text("Kept at root").font(Theme.captionFont).foregroundStyle(.secondary)
                                    } else {
                                        if liveFolder.selectedAction == .moveIntact {
                                            Text("→ \(folder.suggestedDestinationFolder)\(needsApproval ? " · needs approval" : "")")
                                                .font(Theme.captionFont).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                        Picker("Action", selection: Binding(
                                            get: { liveFolder.selectedAction },
                                            set: { organizer.setFolderAction(folder.id, $0) }
                                        )) {
                                            ForEach(FolderTidyAction.allCases, id: \.self) { action in
                                                Text(action.label).tag(action)
                                            }
                                        }
                                        .labelsHidden()
                                        .frame(width: 120)
                                    }
                                }
                            }.frame(minHeight: 240, maxHeight: .infinity)
                        }
                    }
                }
                if let skippedFolders = organizer.folderPlan?.skipped, !skippedFolders.isEmpty {
                    DisclosureGroup("\(skippedFolders.count) skipped system or protected folder\(skippedFolders.count == 1 ? "" : "s")") {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(skippedFolders) { skipped in
                                Text("\(skipped.sourceURL.lastPathComponent) — \(skipped.reason)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                if !mergedUnapproved.isEmpty {
                    let allApproved = mergedUnapproved.allSatisfy { approvedKeys.contains($0.standardizedFileURL.path.lowercased()) }
                    let someApproved = mergedUnapproved.contains { approvedKeys.contains($0.standardizedFileURL.path.lowercased()) }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("Allow Holen to add files and folders to these existing folders:")
                                .font(.caption.weight(.medium))
                            Spacer()
                            if !allApproved {
                                Button("Allow all") {
                                    approved.formUnion(mergedUnapproved)
                                }
                                .controlSize(.small)
                            }
                            if someApproved {
                                Button("Clear") {
                                    let keys = Set(mergedUnapproved.map { $0.standardizedFileURL.path.lowercased() })
                                    approved = approved.filter { !keys.contains($0.standardizedFileURL.path.lowercased()) }
                                }
                                .controlSize(.small)
                            }
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], spacing: 6) {
                            ForEach(mergedUnapproved, id: \.self) { folder in
                                let key = folder.standardizedFileURL.path.lowercased()
                                Toggle(folder.lastPathComponent, isOn: Binding(
                                    get: { approvedKeys.contains(key) },
                                    set: { isOn in
                                        if isOn {
                                            approved.insert(folder)
                                        } else {
                                            approved = approved.filter { $0.standardizedFileURL.path.lowercased() != key }
                                        }
                                    }
                                ))
                                .font(.caption)
                                .lineLimit(1)
                            }
                        }
                    }
                    .padding(10)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                if !plan.skipped.isEmpty {
                    let noRuleCount = plan.skipped.filter { $0.reason == "No matching rule" }.count
                    let skippedTitle = noRuleCount > 0
                        ? "\(plan.skipped.count) file\(plan.skipped.count == 1 ? "" : "s") skipped or not ready yet (\(noRuleCount) need\(noRuleCount == 1 ? "s" : "") a rule)"
                        : "\(plan.skipped.count) file\(plan.skipped.count == 1 ? "" : "s") skipped or not ready yet"
                    DisclosureGroup(skippedTitle, isExpanded: $showSkippedFiles) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(plan.skipped, id: \.sourceURL) { skipped in
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                                            Text(skipped.sourceURL.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                                            Text(skipped.reason).font(.caption).foregroundStyle(.secondary)
                                            if let message = triageMessage[skipped.sourceURL] {
                                                Text(message).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        if skipped.reason == "No matching rule" {
                                            triageControls(for: skipped, root: plan.rootURL)
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 120)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                if excludedCount > 0 {
                    Text("\(excludedCount) excluded").font(Theme.captionFont).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    Task { await organizer.apply(approved); dismiss() }
                } label: {
                    Text("Tidy (\(readyCount))")
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.textOnAccent(accent, scheme: scheme))
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Theme.accent(accent, scheme: scheme), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .disabled(organizer.busy || readyCount == 0)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: Theme.Metrics.previewSheetWidth)
        .frame(minHeight: 560, idealHeight: 640, maxHeight: 760)
        .task { await organizer.preview(activeRoot) }
        .task(id: activeRoot) { triageFolders = await organizer.allowedFolders(in: activeRoot) }
    }

    @ViewBuilder
    private func triageControls(for skipped: SkippedPlanItem, root: URL) -> some View {
        let suggested = ReviewTriage.extensionSuggestion(fileName: skipped.sourceURL.lastPathComponent)
        let suggestedFolder = suggested.flatMap { hint in triageFolders.first { $0.caseInsensitiveCompare(hint) == .orderedSame } }
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Picker("Folder", selection: Binding(
                    get: { triageChoice[skipped.sourceURL] ?? suggestedFolder ?? "" },
                    set: { triageChoice[skipped.sourceURL] = $0 }
                )) {
                    Text("Choose folder").tag("")
                    ForEach(triageFolders, id: \.self) { folder in Text(folder).tag(folder) }
                }
                .labelsHidden().frame(width: 170)
                Toggle("Save as rule", isOn: Binding(
                    get: { triageSaveRule.contains(skipped.sourceURL) },
                    set: { if $0 { triageSaveRule.insert(skipped.sourceURL) } else { triageSaveRule.remove(skipped.sourceURL) } }
                ))
                Button("Move here") {
                    let folder = triageChoice[skipped.sourceURL] ?? suggestedFolder ?? ""
                    guard !folder.isEmpty else { return }
                    Task {
                        let error = await organizer.reviewedMove(skipped, root: root, folder: folder, saveAsRule: triageSaveRule.contains(skipped.sourceURL))
                        triageMessage[skipped.sourceURL] = error ?? "Moved."
                        if error == nil { await organizer.preview(root) }
                    }
                }
                .disabled((triageChoice[skipped.sourceURL] ?? suggestedFolder ?? "").isEmpty || organizer.busy)
                Spacer()
            }
            if let suggested {
                Text("Suggested: \(suggested) (by extension .\(skipped.sourceURL.pathExtension.lowercased()))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct OrganizerRulesView: View {
    @Environment(OrganizerModel.self) private var organizer
    @Environment(DownloadManager.self) private var manager
    @AppStorage(OrganizerModel.aiSortingKey) private var aiEnabled = true
    @State private var plainText = ""
    @State private var editingRule: ClassificationRule?
    @State private var showingEditor = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sorting Rules").font(Theme.sectionHeading)
                    Text("Applied top to bottom: your custom rules first, then Holen's default rules, then Apple AI for anything still unmatched.")
                        .foregroundStyle(.secondary).font(Theme.captionFont)
                }
                plainEnglishBar
                customRulesSection
                defaultRulesSection
                aiFallbackSection
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .sheet(isPresented: $showingEditor) {
            if let rule = editingRule {
                RuleEditorSheet(rule: rule, isNew: !organizer.rules.contains { $0.id == rule.id }) { saved in
                    Task { await organizer.saveUserRule(saved) }
                }
            }
        }
    }

    private var plainEnglishBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add rule in plain English").font(Theme.bodyFont).fontWeight(.medium)
            HStack {
                TextField("e.g. PDFs from stripe.com to Invoices", text: $plainText)
                    .onSubmit { createFromPlainText() }
                Button("Create Rule") { createFromPlainText() }
                    .disabled(plainText.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Add Manually") {
                    editingRule = ClassificationRule(name: "", destinationFolder: "Documents")
                    showingEditor = true
                }
            }
            Text("Holen drafts the rule on this Mac; you can edit it before saving.")
                .font(Theme.captionFont).foregroundStyle(.secondary)
        }
    }

    private func createFromPlainText() {
        let text = plainText
        plainText = ""
        Task {
            let known = await organizer.allowedFolders(in: manager.downloadDirectory)
            let rule = await RuleSynthesizer.synthesize(from: text, knownFolders: known, useModel: aiEnabled)
            editingRule = rule
            showingEditor = true
        }
    }

    private var customRulesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("1. Your custom rules").font(Theme.sectionHeading)
            if organizer.rules.isEmpty {
                Text("No custom rules yet. The defaults below already handle everyday files.")
                    .foregroundStyle(.secondary).font(Theme.captionFont)
            } else {
                List {
                    ForEach(organizer.rules) { rule in
                        HStack(spacing: 10) {
                            Toggle("", isOn: Binding(
                                get: { rule.isEnabled },
                                set: { enabled in var updated = rule; updated.isEnabled = enabled; Task { await organizer.saveUserRule(updated) } }
                            ))
                            .labelsHidden().accessibilityLabel("Enable \(rule.name)")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.name.isEmpty ? "Untitled rule" : rule.name).font(Theme.filenameFont)
                                Text(rule.summaryLine).font(Theme.captionFont).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Edit") { editingRule = rule; showingEditor = true }
                            Button("Delete", role: .destructive) { Task { await organizer.deleteRule(rule.id) } }
                        }
                        .opacity(rule.isEnabled ? 1 : 0.5)
                    }
                    .onMove { offsets, destination in Task { await organizer.moveUserRules(fromOffsets: offsets, toOffset: destination) } }
                }
                .frame(height: CGFloat(min(Double(organizer.rules.count) * 54, 360)))
                Text("Drag to reorder. The first matching enabled rule wins.")
                    .font(Theme.captionFont).foregroundStyle(.secondary)
            }
        }
    }

    private var defaultRulesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("2. Default sorting rules").font(Theme.sectionHeading)
            Text("Transparent, always on, and applied after your rules. Tier 1 homes (Documents, Images, Archives, Installers) stay active even if you confirm only subject folders.")
                .foregroundStyle(.secondary).font(Theme.captionFont)
            DisclosureGroup("Source sites") {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(Layer1Configuration.defaultDomainFolders.sorted { $0.key < $1.key }), id: \.key) { domain, folder in
                        Text("\(domain) to \(folder)").font(Theme.captionFont)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            DisclosureGroup("Filename patterns") {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Layer1Configuration.defaultFilenamePatterns, id: \.label) { pattern in
                        Text("\(pattern.label) to \(pattern.destinationFolder)").font(Theme.captionFont)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            DisclosureGroup("File types") {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(extensionGroups, id: \.folder) { group in
                        Text("\(group.folder): \(group.extensions)").font(Theme.captionFont)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var extensionGroups: [(folder: String, extensions: String)] {
        var byFolder: [String: [String]] = [:]
        for (ext, folder) in Layer1Configuration.defaultExtensionFolders {
            byFolder[folder, default: []].append(ext)
        }
        return byFolder.keys.sorted().map { folder in
            (folder: folder, extensions: "." + byFolder[folder]!.sorted().joined(separator: ", ."))
        }
    }

    private var aiFallbackSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("3. Apple AI fallback").font(Theme.sectionHeading)
            Text(aiEnabled
                ? "On (Settings, Sorting). Apple Intelligence runs on this Mac only when no custom or strong default rule matches, and it can only choose folders you have allowed. If it is unsure, the file stays in Downloads."
                : "Off (Settings, Sorting). Unmatched files stay in Downloads until a rule above matches them.")
                .font(Theme.captionFont).foregroundStyle(.secondary)
            Text("With Media downloads off, video and audio files always stay in Downloads and are never sent to the AI.")
                .font(Theme.captionFont).foregroundStyle(.secondary)
        }
    }
}

struct OrganizerHistoryView: View {
    @Environment(OrganizerModel.self) private var organizer
    @Environment(DownloadManager.self) private var manager
    @State private var resolving: RecoveryIssue?
    private var historyGroups: [(batchID: UUID, entries: [UndoJournalEntry])] {
        var order: [UUID] = []
        var grouped: [UUID: [UndoJournalEntry]] = [:]
        for entry in organizer.history {
            if grouped[entry.batchID] == nil { order.append(entry.batchID) }
            grouped[entry.batchID, default: []].append(entry)
        }
        return order.map { (batchID: $0, entries: grouped[$0] ?? []) }
    }

    @ViewBuilder private func historyRow(_ entry: UndoJournalEntry) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(URL(fileURLWithPath: entry.sourcePath).lastPathComponent).font(Theme.filenameFont)
                let dest = entry.destinationURL?.deletingLastPathComponent().lastPathComponent
                let detail = [dest.map { "→ \($0)" }, entry.whyLine ?? entry.reason, entry.status == .completed ? nil : entry.status.rawValue.capitalized]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                Text(detail).font(Theme.captionFont).foregroundStyle(.secondary)
                if entry.status == .failed, let error = entry.errorMessage {
                    Text(error).font(Theme.captionFont).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            if entry.status == .completed, let url = entry.destinationURL {
                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .accessibilityLabel("Reveal \(url.lastPathComponent) in Finder")
                if entry.hasRecordedOriginalFolder {
                    Button("Restore") { Task { await organizer.restore(entry, manager: manager) } }
                        .accessibilityLabel("Restore \(url.lastPathComponent) to its original folder")
                } else {
                    Text("Older entry — can't restore safely")
                        .font(Theme.captionFont).foregroundStyle(.secondary)
                }
            }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Undo Log").font(Theme.sectionHeading)
                Spacer()
                if organizer.history.contains(where: { $0.status == .completed }) {
                    Button("Restore Last File") { Task { await organizer.undoLast(manager: manager) } }
                }
            }
            ForEach(organizer.recoveryIssues) { issue in
                VStack(alignment: .leading, spacing: 4) {
                    Text("Interrupted \(issue.isRestore ? "restore" : "move") needs your review").fontWeight(.medium)
                    Text("From: \(issue.sourcePath)").textSelection(.enabled)
                    Text("To: \(issue.destinationPath)").textSelection(.enabled)
                    Button("Resolve…") { resolving = issue }.disabled(organizer.busy)
                        .accessibilityLabel("Resolve interrupted \(issue.isRestore ? "restore" : "move") for \(URL(fileURLWithPath: issue.sourcePath).lastPathComponent)")
                }.font(.caption)
            }
            if organizer.history.isEmpty {
                Text("No moved files recorded yet.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                List {
                    ForEach(historyGroups, id: \.batchID) { group in
                        Section {
                            ForEach(group.entries) { entry in
                                historyRow(entry)
                            }
                        } header: {
                            if group.entries.count > 1 {
                                HStack {
                                    Text("\(group.entries.count) files moved together")
                                    Spacer()
                                    if group.entries.contains(where: { $0.status == .completed }) {
                                        Button("Undo sort") {
                                            Task {
                                                let outcome = await organizer.undoBatch(batchID: group.batchID, manager: manager)
                                                if outcome.restored > 0 {
                                                    organizer.message = "Restored \(outcome.restored) \(outcome.restored == 1 ? "file" : "files")." + (outcome.failures.isEmpty ? "" : " \(outcome.failures.count) could not be restored and were left in place.")
                                                }
                                            }
                                        }
                                        .disabled(organizer.busy)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }.padding(16).task { await organizer.refreshHistory() }
        .alert("Resolve interrupted operation?", isPresented: Binding(get: { resolving != nil }, set: { if !$0 { resolving = nil } }), presenting: resolving) { issue in
            Button("Cancel", role: .cancel) { resolving = nil }
            Button("Mark as unresolved file") { Task { await organizer.resolve(issue, manager: manager); resolving = nil } }
        } message: { issue in
            Text("Check both locations first. Holen cannot find the original file. This records your decision and does not move or recover it.\n\nFrom: \(issue.sourcePath)\nTo: \(issue.destinationPath)")
        }
    }
}
