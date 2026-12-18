import AppKit
import HolenCore
import SwiftUI

/// IDM's "Download complete" box.
struct DownloadCompleteView: View {
    let download: Download
    let close: () -> Void
    @AppStorage(Popups.showCompleteKey) private var showComplete = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                CategoryIcon(category: download.category, size: 48)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Download complete").font(.headline).gridCellColumns(2)
                    }
                    GridRow {
                        Text("Address").foregroundStyle(.secondary)
                        Text(download.source.displayURL.absoluteString).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    GridRow {
                        Text("File").foregroundStyle(.secondary)
                        Text(download.destination.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    }
                    GridRow {
                        Text("Size").foregroundStyle(.secondary)
                        Text(Format.size(download.totalBytes))
                    }
                }
            }
            Divider()
            HStack {
                Toggle("Don't show this dialog again", isOn: Binding(get: { !showComplete }, set: { showComplete = !$0 }))
                    .toggleStyle(.checkbox).font(.callout)
                Spacer()
                Button("Open") { NSWorkspace.shared.open(download.destination); close() }
                    .keyboardShortcut(.defaultAction)
                Button("Open Folder") { NSWorkspace.shared.activateFileViewerSelecting([download.destination]); close() }
                Button("Close", action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}
