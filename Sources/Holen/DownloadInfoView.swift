import AppKit
import HolenCore
import HolenOrganizer
import SwiftUI

/// IDM's "Download File Info" dialog: where to save, what to call it, start now or later.
struct DownloadInfoView: View {
    @Environment(DownloadManager.self) private var manager
    @Bindable var draft: DownloadDraft
    let start: (_ now: Bool) -> Void
    let cancel: () -> Void
    @AppStorage(Popups.askBeforeDownloadKey) private var askBeforeDownload = true

    private var savePath: Binding<String> {
        Binding {
            draft.directory.appendingPathComponent(draft.fileName).path
        } set: { path in
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            draft.directory = url.deletingLastPathComponent()
            draft.fileName = url.lastPathComponent
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                CategoryIcon(category: HolenCore.Category(fileName: draft.fileName), size: 48)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        Text("URL").gridColumnAlignment(.trailing)
                        Text(draft.address.absoluteString)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            .padding(.horizontal, 6).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.separator))
                    }
                    GridRow {
                        Text("Category")
                        Text(HolenCore.Category(fileName: draft.fileName).title + (draft.quality.isEmpty ? "" : "  ·  \(draft.quality)"))
                    }
                    GridRow {
                        Text("Save As")
                        HStack(spacing: 6) {
                            TextField("", text: savePath).textFieldStyle(.roundedBorder).disabled(draft.loading)
                                .accessibilityLabel("Save location")
                            Button("…", action: chooseLocation).disabled(draft.loading)
                                .accessibilityLabel("Choose download location")
                                .help("Choose download location")
                        }
                    }.disabled(Trial.enabled)
                    if let suggestion = NameRecommendation.suggestedFileName(originalFileName: draft.fileName, sourceURL: draft.address, pageTitle: draft.pageTitle) {
                        GridRow {
                            Text("Suggested")
                            Button("Use \(suggestion)") { draft.fileName = suggestion }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("Replace the generic filename with \(suggestion)")
                        }
                    }
                    GridRow {
                        Text("Description")
                        TextField("", text: $draft.note).textFieldStyle(.roundedBorder)
                    }
                }
            }
            HStack {
                if draft.loading {
                    ProgressView().controlSize(.small)
                    Text("Getting file information…").foregroundStyle(.secondary)
                } else if let problem = draft.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(2)
                }
                Spacer()
                if !draft.sizeText.isEmpty { Text("Size: \(draft.sizeText)").monospacedDigit() }
            }
            .font(.callout)
            Divider()
            HStack {
                Toggle("Don't show this dialog again", isOn: Binding(get: { !askBeforeDownload }, set: { askBeforeDownload = !$0 }))
                    .toggleStyle(.checkbox).font(.callout)
                Spacer()
                Button("Download Later") { start(false) }.disabled(draft.loading || draft.fileName.isEmpty)
                Button("Start Download") { start(true) }
                    .keyboardShortcut(.defaultAction).disabled(draft.loading || draft.fileName.isEmpty)
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 620)
        .task { await draft.load(using: manager) }
    }

    private func chooseLocation() {
        let panel = NSSavePanel()
        panel.directoryURL = draft.directory
        panel.nameFieldStringValue = draft.fileName
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            draft.directory = url.deletingLastPathComponent()
            draft.fileName = url.lastPathComponent
        }
    }
}
