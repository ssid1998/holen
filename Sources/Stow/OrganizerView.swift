import AppKit
import MDMCore
import StowAppSupport
import StowOrganizer
import SwiftUI

struct TidyPreviewSheet: View {
    @Environment(OrganizerModel.self) private var organizer
    @Environment(DownloadManager.self) private var manager
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @AppStorage(StowAccentOption.defaultsKey) private var accentOption = StowAccentOption.amber.rawValue
    @State private var approved: Set<URL> = []
    @State private var selectedRoot: URL?

    private var activeRoot: URL { selectedRoot ?? manager.downloadDirectory }
    private var accent: StowAccentOption { StowAccentOption(rawValue: accentOption) ?? .amber }

    var body: some View {
        let items = organizer.plan?.items ?? []
        let includedItems = organizer.plan?.includedItems ?? []
        // Preview must not promise moves Apply will skip: an included item
        // whose existing destination folder is not yet approved is only
        // ready once its folder toggle below is on.
        let readyCount = includedItems.filter { !$0.requiresFolderApproval || approved.contains($0.destinationDirectory) }.count
        let awaitingApprovalCount = includedItems.count - readyCount
        let excludedCount = items.count - includedItems.count
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Preview Tidy").font(Theme.sheetHeading)
                Text("\(readyCount) loose file\(readyCount == 1 ? "" : "s") in \(activeRoot.lastPathComponent) ready to sort\(awaitingApprovalCount > 0 ? " · \(awaitingApprovalCount) waiting for folder approval below" : "") · Existing subfolders untouched")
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
                if plan.items.isEmpty { Text("No files are ready to move.").frame(maxWidth: .infinity, maxHeight: 120) }
                else {
                    List(plan.items) { item in
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(get: { organizer.plan?.items.first(where: { $0.id == item.id })?.isIncluded ?? false }, set: { organizer.include(item.id, $0) }))
                                .labelsHidden().accessibilityLabel("Move \(item.sourceURL.lastPathComponent)")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.sourceURL.lastPathComponent).font(Theme.filenameFont).lineLimit(1).truncationMode(.middle)
                                Text([item.reason, item.sourceApp].compactMap { $0 }.joined(separator: " · "))
                                    .font(Theme.captionFont).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text("→ \(item.destinationFolderName)\(item.requiresFolderApproval && !approved.contains(item.destinationDirectory) ? " · needs folder approval" : "")").font(Theme.bodyFont).foregroundStyle(.secondary)
                        }
                    }.frame(minHeight: 180)
                }
                if !plan.unapprovedExistingFolders.isEmpty {
                    Text("Allow Holen to add files to these existing folders:").font(.caption)
                    ForEach(plan.unapprovedExistingFolders, id: \.self) { folder in
                        Toggle(folder.lastPathComponent, isOn: Binding(get: { approved.contains(folder) }, set: { if $0 { approved.insert(folder) } else { approved.remove(folder) } }))
                    }
                }
                if !plan.skipped.isEmpty {
                    Text("\(plan.skipped.count) file\(plan.skipped.count == 1 ? "" : "s") skipped or not ready yet:").font(.caption).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(plan.skipped, id: \.sourceURL) { skipped in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(skipped.sourceURL.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                                    Text(skipped.reason).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 88)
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
        .padding(24).frame(width: Theme.Metrics.previewSheetWidth).frame(minHeight: 320)
        .task { await organizer.preview(activeRoot) }
    }
}

struct OrganizerRulesView: View {
    @Environment(OrganizerModel.self) private var organizer
    @State private var ext = ""
    @State private var folder = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sorting Rules").font(Theme.sectionHeading)
            Text("Custom rules take priority over Holen's built-in sorting rules.").foregroundStyle(.secondary)
            HStack {
                TextField("Extension, e.g. pdf", text: $ext)
                TextField("Folder name", text: $folder)
                Button("Add Rule") { Task { await organizer.saveRule(extension: ext, folder: folder); ext = ""; folder = "" } }
            }
            List(organizer.rules) { rule in
                HStack {
                    Text(".\(rule.fileExtension ?? "") → \(rule.destinationFolder)")
                    Spacer()
                    Button("Remove") { Task { await organizer.deleteRule(rule.id) } }
                }
            }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct OrganizerHistoryView: View {
    @Environment(OrganizerModel.self) private var organizer
    @Environment(DownloadManager.self) private var manager
    @State private var resolving: RecoveryIssue?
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
                List(organizer.history) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(URL(fileURLWithPath: entry.sourcePath).lastPathComponent).font(Theme.filenameFont)
                            let dest = entry.destinationURL?.deletingLastPathComponent().lastPathComponent
                            let detail = [dest.map { "→ \($0)" }, entry.reason, entry.status == .completed ? nil : entry.status.rawValue.capitalized]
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
