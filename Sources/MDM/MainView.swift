import MDMCore
import SwiftUI

/// IDM's category tree: All Downloads with one child per file type, then Unfinished and Finished.
enum SidebarItem: Hashable {
    case all, unfinished, finished
    case category(MDMCore.Category)

    func includes(_ download: Download) -> Bool {
        switch self {
        case .all: true
        case .unfinished: download.status != .completed
        case .finished: download.status == .completed
        case .category(let category): download.category == category
        }
    }

    var title: String {
        switch self {
        case .all: "All Downloads"
        case .unfinished: "Unfinished"
        case .finished: "Finished"
        case .category(let category): category.title
        }
    }

    var symbol: String {
        switch self {
        case .all: "folder.fill"
        case .unfinished: "arrow.down.circle.fill"
        case .finished: "checkmark.circle.fill"
        case .category(let category): category.symbol
        }
    }
}

struct MainView: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(Popups.self) private var popups
    @State private var sidebar: SidebarItem = .all
    @State private var selection: Set<UUID> = []
    @State private var showingAdd = false
    @State private var allExpanded = true

    private var visible: [Download] { manager.downloads.filter(sidebar.includes) }
    /// The selected download, or with nothing selected the first one running, so the drawer is rarely empty.
    private var drawerDownload: Download? {
        if selected.count == 1 { return selected[0] }
        return selection.isEmpty ? manager.downloads.first { $0.status.isActive } : nil
    }
    private var selected: [Download] { manager.downloads.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                categories.frame(minWidth: 170, idealWidth: 190, maxWidth: 260)
                VStack(spacing: 0) {
                    DownloadTable(downloads: visible, selection: $selection)
                    if let download = drawerDownload {
                        Divider()
                        DetailsDrawer(download: download)
                    }
                }
                .frame(minWidth: 500)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $showingAdd) { AddURLSheet() }
        .onReceive(NotificationCenter.default.publisher(for: .showAddURL)) { _ in showingAdd = true }
        .onChange(of: manager.downloads.filter(\.status.isActive).count) { _, active in
            NSApp.dockTile.badgeLabel = active > 0 ? String(active) : nil
        }
    }

    private var categories: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Categories").font(.callout).padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor))
            Divider()
            List(selection: $sidebar) {
                DisclosureGroup(isExpanded: $allExpanded) {
                    ForEach(MDMCore.Category.allCases.filter { $0 != .other }, id: \.self) { category in
                        treeRow(.category(category))
                    }
                } label: {
                    treeRow(.all)
                }
                treeRow(.unfinished)
                treeRow(.finished)
            }
            .listStyle(.plain)
        }
    }

    private func treeRow(_ item: SidebarItem) -> some View {
        Label {
            Text(item.title)
        } icon: {
            Image(systemName: item.symbol).foregroundStyle(item == .finished ? .green : (item == .all || item == .unfinished ? .orange : .secondary))
        }
        .tag(item)
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            ToolButton("Add URL", "plus.circle.fill", .green) { showingAdd = true }
            ToolButton("Resume", "play.fill", .blue, enabled: selected.contains(where: \.status.canStart)) {
                selected.forEach { manager.resume($0.id) }
            }
            ToolButton("Stop", "pause.fill", .blue, enabled: selected.contains { $0.status.isActive || $0.status == .queued }) {
                selected.forEach { manager.pause($0.id) }
            }
            ToolButton("Stop All", "stop.fill", .red, enabled: manager.downloads.contains { $0.status.isActive || $0.status == .queued }) {
                manager.pauseAll()
            }
            ToolButton("Delete", "xmark", .red, enabled: !selection.isEmpty) {
                manager.remove(selection, deleteFiles: false)
                selection = []
            }
            ToolButton("Clear Done", "trash.fill", .blue, enabled: manager.downloads.contains { $0.status == .completed }) {
                manager.remove(Set(manager.downloads.filter { $0.status == .completed }.map(\.id)), deleteFiles: false)
            }
            SettingsLink {
                ToolLabel(title: "Options", symbol: "gearshape.fill", color: .blue, enabled: true)
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

/// A big icon-over-label button, like IDM's main toolbar.
private struct ToolButton: View {
    let title: String
    let symbol: String
    let color: Color
    let enabled: Bool
    let action: () -> Void

    init(_ title: String, _ symbol: String, _ color: Color, enabled: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.color = color
        self.enabled = enabled
        self.action = action
    }

    var body: some View {
        Button(action: action) { ToolLabel(title: title, symbol: symbol, color: color, enabled: enabled) }
            .buttonStyle(.plain)
            .disabled(!enabled)
    }
}

private struct ToolLabel: View {
    let title: String
    let symbol: String
    let color: Color
    let enabled: Bool
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(enabled ? color : Color.gray.opacity(0.45))
                .frame(height: 26)
            Text(title).font(.system(size: 12)).foregroundStyle(enabled ? .primary : .secondary)
        }
        .frame(minWidth: 74)
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .background(hovering && enabled ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
