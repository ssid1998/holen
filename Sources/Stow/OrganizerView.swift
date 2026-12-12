import AppKit
import MDMCore
import Observation
import StowOrganizer
import SwiftUI

#if canImport(FoundationModels)
import FoundationModels
#endif

@MainActor @Observable
final class OrganizerModel {
    nonisolated static let watchDesktopKey = "watchDesktopFolder"
    nonisolated static let onboardingKey = "hasCompletedOnboarding"
    nonisolated static let cloudAutomaticKey = "aiCloudAutomaticAllowed"

    let planner: SweepPlanner
    let mover: ExclusiveMover
    let journal: UndoJournal
    let recent: RecentDownloadsHardlinkStore
    let dock: DockStackManager
    var plan: SweepPlan?
    var busy = false
    var message: String?
    var lastMoves: [MoveResult] = []
    var history: [UndoJournalEntry] = []
    var recoveryIssues: [RecoveryIssue] = []
    var rules: [ClassificationRule] = []
    var watchDesktop = false
    var onboardingComplete = false
    var isWatching = false
    let supportDirectory: URL
    private let rulesURL: URL
    private let testRoot: URL?
    var isIsolated: Bool { testRoot != nil }
    var canOfferDockSetup: Bool {
        #if STOW_BETA
        false
        #else
        !isIsolated
        #endif
    }
    private var automaticTask: Task<Void, Never>?
    private var watcher: DirectoryWatcher?
    private var watchedRootsKey: [String] = []
    private var scanInProgress = false
    private(set) var historyRecovered = false

    var desktopDirectory: URL {
        if let testRoot {
            let desktop = testRoot.appendingPathComponent("Desktop", isDirectory: true)
            try? FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
            return desktop
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    func watchedRoots(for manager: DownloadManager) -> [URL] {
        var roots = [manager.downloadDirectory]
        if watchDesktop {
            let desktop = desktopDirectory
            if desktop.standardizedFileURL.resolvingSymlinksInPath().path != manager.downloadDirectory.standardizedFileURL.resolvingSymlinksInPath().path {
                roots.append(desktop)
            }
        }
        return roots
    }

    init(support: URL, safety: SafetyGate, metadata: SourceMetadataStore, manager: DownloadManager, testRoot: URL? = nil) {
        self.testRoot = testRoot
        self.supportDirectory = support
        let journal = UndoJournal(fileURL: support.appendingPathComponent("undo.jsonl"))
        let recent: RecentDownloadsHardlinkStore
        if let testRoot {
            let trash = testRoot.appendingPathComponent("TestTrash", isDirectory: true)
            recent = RecentDownloadsHardlinkStore(recentDirectory: support.appendingPathComponent("Recent Downloads"), indexFileURL: support.appendingPathComponent("recent-index.json"), retireItem: { url in
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
            })
        } else {
            recent = RecentDownloadsHardlinkStore(recentDirectory: support.appendingPathComponent("Recent Downloads"), indexFileURL: support.appendingPathComponent("recent-index.json"))
        }
        let mover = ExclusiveMover(journal: journal, safetyGate: safety, recentStore: recent)
        let rulesURL = support.appendingPathComponent("rules.json")
        let rules = (try? Data(contentsOf: rulesURL)).flatMap { try? JSONDecoder().decode([ClassificationRule].self, from: $0) } ?? []
        var config = Layer1Configuration.default
        config.userRules = rules
        self.rulesURL = rulesURL
        self.rules = rules
        let dock: DockStackManager
        if let testRoot {
            dock = DockStackManager(backend: PlistFileDockBackend(plistURL: testRoot.appendingPathComponent("test-dock.plist")), supportDirectory: support, downloadsDirectory: testRoot.appendingPathComponent("Downloads"), recentDirectory: support.appendingPathComponent("Recent Downloads"), restartDock: {})
        } else {
            dock = DockStackManager(supportDirectory: support, recentDirectory: support.appendingPathComponent("Recent Downloads"))
        }
        self.dock = dock
        self.journal = journal
        self.recent = recent
        self.mover = mover
        self.planner = SweepPlanner(safetyGate: safety, mover: mover, metadataStore: metadata, configuration: config, policyStateURL: support.appendingPathComponent("sort-policy.json"), onMoved: { result in
            await MainActor.run { _ = manager.syncMovedDownload(from: result.sourceURL, to: result.destinationURL) }
        })
    }

    func dockEnabled() async -> Bool { await dock.currentState()?.isActive ?? false }
    func setDockEnabled(_ enabled: Bool) async throws -> Bool {
        if enabled { _ = try await dock.enable(); return true }
        let result = try await dock.disable()
        if result == .leftUntouchedUserModified { message = "Your Dock stack was changed separately, so Holen left it untouched." }
        return false
    }

    func recentEntries() async -> [RecentHardlinkEntry] { await recent.entries() }
    func restoreRecent(_ item: RecentHardlinkEntry, manager: DownloadManager) async {
        do {
            let entries = try await journal.entries()
            guard let match = entries.last(where: { $0.status == .completed && $0.actualDestinationPath == item.originalPath }) else {
                message = "No restorable history was found for this file."
                return
            }
            await restore(match, manager: manager)
        } catch { message = "Could not load undo history: \(error.localizedDescription)" }
    }

    func refreshHistory() async {
        do { history = try await journal.entries().sorted { $0.timestamp > $1.timestamp } }
        catch { message = "Could not load undo history: \(error.localizedDescription)" }
    }
    func saveRule(extension fileExtension: String, folder: String) async {
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n")).lowercased()
        let name = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber }),
              !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":") else {
            message = "Enter a file extension and a single folder name."
            return
        }
        var updated = rules
        updated.append(ClassificationRule(name: ".\(ext)", destinationFolder: name, fileExtension: ext))
        do {
            try JSONEncoder().encode(updated).write(to: rulesURL, options: .atomic)
            rules = updated
            var config = Layer1Configuration.default
            config.userRules = updated
            await planner.setConfiguration(config)
        } catch { message = "Could not save rule: \(error.localizedDescription)" }
    }
    func deleteRule(_ id: UUID) async {
        let updated = rules.filter { $0.id != id }
        do {
            try JSONEncoder().encode(updated).write(to: rulesURL, options: .atomic)
            rules = updated
            var config = Layer1Configuration.default
            config.userRules = updated
            await planner.setConfiguration(config)
        } catch { message = "Could not save rules: \(error.localizedDescription)" }
    }
    func restore(_ entry: UndoJournalEntry, manager: DownloadManager) async {
        guard historyRecovered else { message = "Resolve the interrupted file operation before continuing."; return }
        guard !busy, !scanInProgress else { message = "A file check is running. Please retry in a moment."; return }
        busy = true
        defer { busy = false }
        do {
            let result = try await mover.restore(entryID: entry.id)
            _ = manager.syncMovedDownload(from: result.fromURL, to: result.restoredURL)
            await refreshHistory()
            message = "Restored \(result.restoredURL.lastPathComponent)."
        } catch { message = "Could not restore file: \(error.localizedDescription)" }
    }

    var modelsDirectory: URL { supportDirectory.appendingPathComponent("Models") }
    var llamaCliURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/llama-cli") }
    var isLlamaCliInstalled: Bool { FileManager.default.isExecutableFile(atPath: llamaCliURL.path) }

    func directClassifier(modelID: String? = nil) -> Layer2Classifier? {
        let id = modelID ?? UserDefaults.standard.string(forKey: "directModelTier") ?? "balanced"
        guard let selected = DirectModelCatalog.model(id) else { return nil }
        let engine = LlamaCppClassificationEngine(model: selected, modelDirectory: modelsDirectory, executable: llamaCliURL)
        return Layer2Classifier(engine: engine)
    }

    func configureAI(enabled: Bool, engine: String, ollamaModel: String, cloudEndpoint: String = "",
                     cloudModel: String = "", cloudSnippet: Bool = false, cloudAutomatic: Bool = false) async {
        guard enabled else { await planner.setLayer2(nil); return }
        switch AIEngineChoice(rawValue: engine) ?? .apple {
        case .apple:
            let model = AppleClassificationEngine.isAvailable ? Layer2Classifier(engine: AppleClassificationEngine()) : nil
            await planner.setLayer2(model, allowAutomatic: true)
        case .direct:
            await planner.setLayer2(directClassifier(), allowAutomatic: true)
        case .ollama:
            await planner.setLayer2(Layer2Classifier(engine: OllamaClassificationEngine(model: ollamaModel)), allowAutomatic: true)
        case .byok:
            guard !isIsolated else { await planner.setLayer2(nil); return }
            let model = BYOKClassificationEngine(endpoint: cloudEndpoint, model: cloudModel, includeSnippet: cloudSnippet)
            await planner.setLayer2(Layer2Classifier(engine: model), allowAutomatic: cloudAutomatic)
        }
    }

    func recoverAndStart(manager: DownloadManager) async {
        busy = true
        defer { busy = false }
        do {
            _ = try await journal.reconcileUnfinished()
            historyRecovered = true
            recoveryIssues = []
            startAutomaticSorting(manager: manager)
        } catch {
            historyRecovered = false
            recoveryIssues = (try? await journal.recoveryIssues()) ?? []
            await refreshHistory()
            pauseWatching()
            message = "Sorting is paused because undo history could not be recovered: \(error.localizedDescription)"
        }
    }

    func resolve(_ issue: RecoveryIssue, manager: DownloadManager) async {
        guard !busy, !scanInProgress else { return }
        busy = true
        do {
            try await journal.resolveRecovery(issue)
            busy = false
            await recoverAndStart(manager: manager)
            await refreshHistory()
        } catch {
            busy = false
            message = "Could not record your decision: \(error.localizedDescription)"
        }
    }

    func startAutomaticSorting(manager: DownloadManager) {
        guard onboardingComplete else { return }
        guard historyRecovered else {
            message = "Sorting is paused because undo history has not been recovered. Check the original and destination folders, then choose Retry Recovery."
            return
        }
        let roots = watchedRoots(for: manager)
        let keys = roots.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        if watchedRootsKey != keys || watcher == nil {
            watcher?.stop()
            watchedRootsKey = keys
            let watcher = DirectoryWatcher(roots: roots) { [weak self, weak manager] _ in
                Task { @MainActor in
                    guard let self, let manager else { return }
                    await self.scanAutomatically(manager: manager)
                }
            }
            self.watcher = watcher
            watcher.start()
        }
        isWatching = true
        guard automaticTask == nil else { return }
        automaticTask = Task { [weak self, weak manager] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self, let manager else { return }
                await self.scanAutomatically(manager: manager)
            }
        }
    }

    func pauseWatching() {
        watcher?.stop()
        watcher = nil
        automaticTask?.cancel()
        automaticTask = nil
        watchedRootsKey = []
        isWatching = false
    }

    private func scanAutomatically(manager: DownloadManager) async {
        guard isWatching, !busy, !scanInProgress else { return }
        scanInProgress = true
        defer { scanInProgress = false }
        for root in watchedRoots(for: manager) {
            let results = await planner.autoSortNewFiles(in: root)
            if let failure = results.flatMap(\.failures).first {
                if failure.recoveryRequired {
                    await recoverAndStart(manager: manager)
                    return
                }
                pauseWatching()
                message = "Automatic sorting paused. \(failure.item.sourceURL.lastPathComponent): \(failure.errorDescription)"
                return
            }
        }
    }

    func preview(_ root: URL) async {
        guard !busy else { return }
        busy = true
        plan = await planner.preview(in: root)
        busy = false
    }
    func include(_ id: UUID, _ value: Bool) { plan?.setIncluded(value, for: id) }
    func apply(_ approvals: Set<URL>) async {
        guard historyRecovered else { message = "Resolve the interrupted file operation before continuing."; return }
        guard !busy, !scanInProgress else { message = "A file check is running. Please retry in a moment."; return }
        guard let plan else { return }
        busy = true
        let result = await planner.apply(plan, approvedExistingFolders: approvals)
        lastMoves = result.moved
        await refreshHistory()
        let summary = "Moved \(result.moved.count) file\(result.moved.count == 1 ? "" : "s"). Skipped \(result.skippedGateOrChanged.count + result.skippedAwaitingFolderApproval.count). Failed \(result.failures.count)."
        if let failure = result.failures.first {
            message = "\(summary) \(failure.item.sourceURL.lastPathComponent): \(failure.errorDescription)"
        } else {
            message = summary
        }
        self.plan = nil
        busy = false
    }
    func undoLast(manager: DownloadManager) async {
        guard historyRecovered else { message = "Resolve the interrupted file operation before continuing."; return }
        guard !busy, !scanInProgress else { message = "A file check is running. Please retry in a moment."; return }
        busy = true
        defer { busy = false }
        let entryID: UUID?
        if let last = lastMoves.last {
            entryID = last.entryID
        } else {
            let entries = (try? await journal.entries()) ?? []
            entryID = entries.last(where: { $0.status == .completed })?.id
        }
        guard let targetID = entryID else {
            message = "No moved files to restore."
            return
        }
        do {
            let restored = try await mover.restore(entryID: targetID)
            _ = manager.syncMovedDownload(from: restored.fromURL, to: restored.restoredURL)
            lastMoves.removeAll { $0.entryID == targetID }
            await refreshHistory()
            message = "Restored \(restored.restoredURL.lastPathComponent)."
        } catch { message = "Could not restore file: \(error.localizedDescription)" }
    }

    func installedOllamaModels() async -> [String] {
        guard let url = URL(string: "http://127.0.0.1:11434/api/tags") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return [] }
        return models.compactMap { $0["name"] as? String }
    }

    func checkAIAvailability(engine: String, ollamaModel: String, cloudEndpoint: String, cloudModel: String) async -> String {
        switch AIEngineChoice(rawValue: engine) ?? .apple {
        case .apple:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                switch SystemLanguageModel.default.availability {
                case .available: return "Apple on-device model is ready on this Mac."
                case .unavailable(let reason): return "Apple on-device model is unavailable (\(reason))."
                }
            }
            #endif
            return "Apple on-device sorting requires macOS 26 or newer."
        case .direct:
            let id = UserDefaults.standard.string(forKey: "directModelTier") ?? "balanced"
            guard let selected = DirectModelCatalog.model(id) else { return "Choose a local model." }
            guard isLlamaCliInstalled else { return "The local model runner isn’t installed in this build, so sorting stays on offline rules." }
            let downloader = DirectModelDownloader(directory: modelsDirectory)
            let verified = await Task.detached { downloader.isVerified(selected) }.value
            return verified ? "Local model is verified and ready." : "Download a verified model to use it."
        case .ollama:
            let models = await installedOllamaModels()
            guard !models.isEmpty else { return "Ollama is not reachable on 127.0.0.1:11434." }
            let trimmed = ollamaModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if models.contains(trimmed) {
                return "Ollama is running and \(trimmed) is installed."
            }
            return "Ollama is running, but \(trimmed) was not found. Installed: \(models.joined(separator: ", "))."
        case .byok:
            guard let components = URLComponents(string: cloudEndpoint),
                  components.scheme?.lowercased() == "https",
                  components.host != nil,
                  !cloudModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "Enter a valid HTTPS endpoint, model name, and Keychain API key."
            }
            return "Cloud provider configuration looks valid (HTTPS endpoint and model set)."
        }
    }
}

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
        let includedCount = organizer.plan?.includedItems.count ?? 0
        let excludedCount = items.count - includedCount
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Preview Sweep").font(Theme.sheetHeading)
                Text("\(items.count) loose file\(items.count == 1 ? "" : "s") in \(activeRoot.lastPathComponent) ready to sort · Existing subfolders untouched")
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
                if plan.items.isEmpty { Text("No files are ready to move.").frame(maxWidth: .infinity, minHeight: 120) }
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
                            Text("→ \(item.destinationFolderName)").font(Theme.bodyFont).foregroundStyle(.secondary)
                        }
                    }.frame(minHeight: 180)
                }
                if !plan.unapprovedExistingFolders.isEmpty {
                    Text("Allow Holen to add files to these existing folders:").font(.caption)
                    ForEach(plan.unapprovedExistingFolders, id: \.self) { folder in
                        Toggle(folder.lastPathComponent, isOn: Binding(get: { approved.contains(folder) }, set: { if $0 { approved.insert(folder) } else { approved.remove(folder) } }))
                    }
                }
                if !plan.skipped.isEmpty { Text("\(plan.skipped.count) files skipped or not ready.").font(.caption).foregroundStyle(.secondary) }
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
                    Text("Tidy (\(includedCount))")
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.textOnAccent(accent, scheme: scheme))
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Theme.accent(accent, scheme: scheme), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .disabled(organizer.busy || includedCount == 0)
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
                    Button("Restore Last") { Task { await organizer.undoLast(manager: manager) } }
                }
            }
            ForEach(organizer.recoveryIssues) { issue in
                VStack(alignment: .leading, spacing: 4) {
                    Text("Interrupted \(issue.isRestore ? "restore" : "move") needs your review").fontWeight(.medium)
                    Text("From: \(issue.sourcePath)").textSelection(.enabled)
                    Text("To: \(issue.destinationPath)").textSelection(.enabled)
                    Button("Resolve…") { resolving = issue }.disabled(organizer.busy)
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
                            Button("Restore") { Task { await organizer.restore(entry, manager: manager) } }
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
