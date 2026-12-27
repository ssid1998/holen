import AppKit
import HolenCore
import SwiftUI

enum BrowserSetupVariant {
    case settings, onboarding
}

struct BrowserSetupView: View {
    let authStore: BridgeAuthStore
    var variant: BrowserSetupVariant = .settings
    var connectionChanged: (Bool) -> Void = { _ in }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rows: [BrowserRowModel] = []
    @State private var isChecking = false
    @State private var connectTarget: InstalledBrowser?
    @State private var manageTargetID: String?

    private var surfaceColor: Color {
        scheme == .dark ? Color(hex: "262626") : Color(hex: "F6F6F6")
    }

    private let hairlineColor = Color.primary.opacity(0.08)
    private var accentTint: Color { scheme == .dark ? Color(hex: "F59E0B") : Color(hex: "B45309") }
    private var successTint: Color { scheme == .dark ? Color(hex: "30D158") : Color(hex: "1F883D") }

    var body: some View {
        Group {
            if variant == .onboarding {
                onboardingBody
            } else {
                settingsBody
            }
        }
        .font(.callout)
        .onAppear {
            reloadRows(checking: false)
        }
        .task {
            while !Task.isCancelled {
                reloadRows(checking: isChecking)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onChange(of: rows, initial: true) { _, current in
            connectionChanged(current.contains { row in
                if case .connected = row.state { return true }
                return false
            })
        }
        .sheet(item: $connectTarget) { installed in
            ConnectBrowserSheet(
                installed: installed,
                authStore: authStore,
                extensionInstalled: extensionInstalled,
                onChanged: { reloadRows(checking: false) }
            )
        }
        .sheet(isPresented: Binding(
            get: { manageTarget != nil },
            set: { if !$0 { manageTargetID = nil } }
        )) {
            if let target = manageTarget {
                ManageBrowserSheet(
                    row: target,
                    authStore: authStore,
                    onChanged: { reloadRows(checking: false) },
                    onDismiss: { manageTargetID = nil }
                )
            }
        }
    }

    private var settingsBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            if rows.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No supported browsers found in Applications.")
                        .foregroundStyle(.secondary)
                    if extensionInstalled {
                        HStack(spacing: 8) {
                            Button("Show Extension Folder") {
                                NSWorkspace.shared.activateFileViewerSelecting([ExtensionInstaller.installedURL])
                            }
                            Button("Copy Path") { copy(ExtensionInstaller.installedURL.path) }
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(displayRows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Divider()
                        }
                        browserRow(row)
                    }
                }
                .animation(orderAnimation, value: displayRows.map(\.id))
            }

            HStack(alignment: .firstTextBaseline) {
                Text("Connect Holen in each browser you use.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Button("Refresh") {
                    Task { await refresh(showChecking: true) }
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .accessibilityLabel("Refresh browsers")
            }
        }
    }

    private var onboardingBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            if rows.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "globe")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No supported browsers found")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.primary)
                        Text("You can connect one later in Settings.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10).fill(surfaceColor))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(hairlineColor, lineWidth: 1))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(displayRows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Rectangle().fill(hairlineColor).frame(height: 1)
                        }
                        onboardingBrowserRow(row)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(surfaceColor))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(hairlineColor, lineWidth: 1))
                .animation(orderAnimation, value: displayRows.map(\.id))
            }

            HStack(alignment: .firstTextBaseline) {
                Button("Refresh browsers") {
                    Task { await refresh(showChecking: true) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(accentTint)
                .accessibilityLabel("Refresh browsers")
                Spacer(minLength: 10)
                Text("Skipping is fine — ~/Downloads is always watched")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func onboardingBrowserRow(_ row: BrowserRowModel) -> some View {
        HStack(alignment: .center, spacing: 12) {
            browserIcon(for: row)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.primary)
                Text(onboardingSubtitle(for: row))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            if isConnected(row.state) {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                    Text("Connected")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(successTint)
            } else {
                rowAction(for: row)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func isConnected(_ state: BrowserConnectionState) -> Bool {
        if case .connected = state { return true }
        return false
    }

    private func onboardingSubtitle(for row: BrowserRowModel) -> String {
        switch row.state {
        case .connected:
            if row.title == "Search" {
                return "Native right-click “Download with Holen” active"
            }
            return "Extension ready · Leave “Capture browser downloads” on"
        case .pairedInactive:
            return row.state.statusText
        case .checking:
            return "Checking…"
        case .notConnected:
            return "Not connected yet"
        case .setupUnavailable:
            return row.state.statusText
        }
    }

    /// Connected browsers first (see BrowserCatalog.sortedForDisplay), so
    /// a browser that just connected moves to the top of the list on the
    /// next 1-second refresh.
    private var displayRows: [BrowserRowModel] {
        BrowserCatalog.sortedForDisplay(rows)
    }

    private var orderAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.3)
    }

    private var manageTarget: BrowserRowModel? {
        guard let manageTargetID else { return nil }
        return rows.first { $0.id == manageTargetID && !$0.connections.isEmpty }
    }

    private var extensionInstalled: Bool {
        FileManager.default.fileExists(
            atPath: ExtensionInstaller.installedURL.appendingPathComponent("manifest.json").path
        )
    }

    @ViewBuilder
    private func browserRow(_ row: BrowserRowModel) -> some View {
        HStack(alignment: .center, spacing: 10) {
            browserIcon(for: row)
                .frame(width: 20, height: 20)

            Text(row.title)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor(for: row.state))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)

                Text(row.state.statusText)
                    .font(.callout)
                    .foregroundStyle(statusTextColor(for: row.state))
                    .fixedSize(horizontal: false, vertical: true)
            }

            rowAction(for: row)
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func rowAction(for row: BrowserRowModel) -> some View {
        if row.state.isPaired {
            Button("Manage") {
                manageTargetID = row.id
            }
            .controlSize(.small)
            .accessibilityLabel("Manage \(row.title)")
        } else if case .notConnected = row.state, let installed = row.installedBrowser {
            Button("Connect") {
                connectTarget = installed
            }
            .controlSize(.small)
            .accessibilityLabel("Connect \(row.title)")
        }
    }

    @ViewBuilder
    private func browserIcon(for row: BrowserRowModel) -> some View {
        if let appURL = row.installedBrowser?.appURL {
            Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .accessibilityHidden(true)
        } else {
            Image(systemName: "globe")
                .font(.body)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private func statusColor(for state: BrowserConnectionState) -> Color {
        switch state {
        case .connected:
            return .green
        case .pairedInactive:
            return .orange
        case .checking, .notConnected, .setupUnavailable:
            return .secondary.opacity(0.45)
        }
    }

    private func statusTextColor(for state: BrowserConnectionState) -> Color {
        switch state {
        case .connected:
            return .primary
        case .pairedInactive:
            return .primary
        case .checking, .notConnected, .setupUnavailable:
            return .secondary
        }
    }

    private func reloadRows(checking: Bool) {
        let installed = BrowserCatalog.discoverInstalledBrowsers { bundleID in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        }
        rows = BrowserCatalog.resolveRows(
            installedBrowsers: installed,
            connections: authStore.allConnections(),
            isChecking: checking
        )
    }

    private func refresh(showChecking: Bool) async {
        if showChecking {
            isChecking = true
            reloadRows(checking: true)
            try? await Task.sleep(for: .milliseconds(250))
            isChecking = false
        }
        reloadRows(checking: false)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct ConnectBrowserSheet: View {
    let installed: InstalledBrowser
    let authStore: BridgeAuthStore
    let extensionInstalled: Bool
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pairingCode = ""
    @State private var cooldown = PairingCodeCooldown()
    @State private var cooldownResetCount = 0
    @State private var copiedCode = false
    @State private var copiedURL = false
    @State private var initialConnectionIDs: Set<String> = []
    @State private var initialLatestSeen: Date = .distantPast
    @State private var pairedInSession = false

    private var browser: SupportedBrowser { installed.browser }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: installed.appURL.path))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                Text("Connect \(browser.displayName)")
                    .font(.headline)
                Spacer()
            }

            if pairedInSession {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Connected to \(browser.displayName).")
                        .font(.body)
                }
                .padding(.vertical, 4)
            } else {
                stepsView
                pairingCodeSection
            }

            HStack {
                Spacer()
                if pairedInSession {
                    Button("Done") {
                        onChanged()
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear {
            pairingCode = authStore.currentPairingCode()
            cooldown.reset()
            cooldownResetCount += 1
            let existing = matchingConnections()
            initialConnectionIDs = Set(existing.map(\.id))
            initialLatestSeen = existing.map(\.lastSeenAt).max() ?? .distantPast
        }
        .task {
            while !Task.isCancelled {
                pairingCode = authStore.currentPairingCode()
                let current = matchingConnections()
                let hasNewConnection = current.contains { !initialConnectionIDs.contains($0.id) }
                let hasNewerActivity = (current.map(\.lastSeenAt).max() ?? .distantPast) > initialLatestSeen
                if hasNewConnection || hasNewerActivity {
                    pairedInSession = true
                    onChanged()
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .task(id: cooldownResetCount) {
            while !Task.isCancelled && !cooldown.isEnabled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                cooldown.tick()
            }
        }
    }

    @ViewBuilder
    private var stepsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            if browser.engine == .safari {
                Text("1. Open Safari, then go to Settings → Extensions and turn on Holen. It is built into the Holen app, so there is nothing to download or load unpacked.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Open Safari") {
                        openBrowser()
                    }
                    .controlSize(.small)
                }
                Text("2. Click the Holen toolbar button in Safari and enter this one-time pairing code.")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
            if let extensionsPage = browser.extensionsPage {
                HStack(alignment: .center, spacing: 8) {
                    Text("1. Open \(extensionsPage) in \(browser.shortName) and turn on Developer mode.")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(copiedURL ? "Copied" : "Copy URL") {
                        copy(extensionsPage)
                        copiedURL = true
                    }
                    .controlSize(.small)
                    Button("Open \(browser.shortName)") {
                        openBrowser()
                    }
                    .controlSize(.small)
                }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Text("1. Open Extensions settings in \(browser.displayName) and turn on Developer mode.")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Open \(browser.shortName)") {
                        openBrowser()
                    }
                    .controlSize(.small)
                }
            }

            if browser.engine == .webkitUnpacked {
                Text("2. Click Copy Path below, then select Load unpacked. In the folder picker, press ⇧⌘G (Go to Folder), paste with ⌘V, press Return, and choose the folder (if updating, remove and re-load it, then refresh your tab).")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("2. Click Copy Path below, then select Load unpacked in your browser. In the folder picker, press ⇧⌘G (Go to Folder), paste with ⌘V, press Return, then choose the folder.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            if extensionInstalled {
                HStack(spacing: 8) {
                    Button("Show Extension Folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([ExtensionInstaller.installedURL])
                    }
                    .controlSize(.small)
                    Button("Copy Path") {
                        copy(ExtensionInstaller.installedURL.path)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
            } else {
                Text("This build has no installed browser extension. Use the packaged Holen app to install it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text("3. Open the Holen toolbar popup in \(browser.shortName) and enter this one-time pairing code.")
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
    }

    private var pairingCodeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    pairingCodeHeader
                    Spacer(minLength: 8)
                    pairingCodeButtons
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        pairingCodeHeader
                        Spacer()
                    }
                    HStack(spacing: 8) {
                        Spacer()
                        pairingCodeButtons
                    }
                }
            }
            Text("Codes are single-use and stay valid until paired or replaced.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var pairingCodeHeader: some View {
        Text("Pairing code")
            .foregroundStyle(.secondary)
            .fixedSize()
        Text(pairingCode)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize()
    }

    @ViewBuilder
    private var pairingCodeButtons: some View {
        Button(copiedCode ? "Copied" : "Copy Code") {
            copy(pairingCode)
            copiedCode = true
        }
        .disabled(pairingCode.isEmpty)
        .fixedSize()

        Button {
            pairingCode = authStore.rotatePairingCode()
            copiedCode = false
            cooldown.reset()
            cooldownResetCount += 1
        } label: {
            Text(cooldown.buttonLabel)
                .monospacedDigit()
        }
        .disabled(!cooldown.isEnabled)
        .fixedSize()
    }

    private func matchingConnections() -> [ExtensionConnection] {
        authStore.allConnections().filter {
            BrowserCatalog.canonicalBrowserID(for: $0.browserName) == browser.id
        }
    }

    private func openBrowser() {
        NSWorkspace.shared.openApplication(
            at: installed.appURL,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct ManageBrowserSheet: View {
    let row: BrowserRowModel
    let authStore: BridgeAuthStore
    let onChanged: () -> Void
    let onDismiss: () -> Void

    @State private var pendingDisconnect: ExtensionConnection?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if let appURL = row.installedBrowser?.appURL {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "globe")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text("Manage \(row.title)")
                    .font(.headline)
                Spacer()
            }

            Text("Disconnecting removes only that browser profile’s token. Other paired browsers stay connected.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(row.connections.enumerated()), id: \.element.id) { index, conn in
                    if index > 0 { Divider() }
                    connectionRow(conn)
                }
            }

            HStack {
                Spacer()
                Button("Done") {
                    onDismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .confirmationDialog(
            "Disconnect \(row.title)?",
            isPresented: Binding(
                get: { pendingDisconnect != nil },
                set: { if !$0 { pendingDisconnect = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let conn = pendingDisconnect {
                Button("Disconnect", role: .destructive) {
                    authStore.disconnectConnection(id: conn.id)
                    pendingDisconnect = nil
                    onChanged()
                    if row.connections.count <= 1 {
                        onDismiss()
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDisconnect = nil
            }
        } message: {
            Text("This revokes access for \(connectionLabel(for: pendingDisconnect)). You can pair again anytime with a new code.")
        }
    }

    @ViewBuilder
    private func connectionRow(_ conn: ExtensionConnection) -> some View {
        let isActive = Date().timeIntervalSince(conn.lastSeenAt) <= BrowserCatalog.activeConnectionWindow
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(connectionLabel(for: conn))
                    .font(.body)
                Text(detailLine(for: conn, isActive: isActive))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("Disconnect", role: .destructive) {
                pendingDisconnect = conn
            }
            .controlSize(.small)
            .accessibilityLabel("Disconnect \(connectionLabel(for: conn))")
        }
        .padding(.vertical, 8)
    }

    private func connectionLabel(for conn: ExtensionConnection?) -> String {
        guard let conn else { return row.title }
        if let instance = conn.instanceID, !instance.isEmpty {
            return "\(conn.browserName ?? row.title) · Profile \(instance.prefix(8))"
        }
        if let name = conn.browserName, !name.isEmpty {
            return name
        }
        return "Other browser connection"
    }

    private func detailLine(for conn: ExtensionConnection, isActive: Bool) -> String {
        if conn.lastSeenAt == .distantPast {
            return "Paired · Not active since update"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let relative = formatter.localizedString(for: conn.lastSeenAt, relativeTo: Date())
        return isActive ? "Connected · Active \(relative)" : "Paired · Last active \(relative)"
    }
}
