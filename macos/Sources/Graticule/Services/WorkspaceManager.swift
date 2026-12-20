import AppKit
import Combine
import Foundation
import ImageIO
import UniformTypeIdentifiers


@MainActor
final class WorkspaceManager: ObservableObject {
    static var shared: WorkspaceManager { AppWorkspaceRegistry.shared.primaryLocal }

    let id: UUID
    let isPrimaryLocal: Bool
    let ownsRPC: Bool
    let environment: BackendEnvironment
    let rpc: RPCClient
    let sshManager = SSHTunnelManager()

    var tabbingIdentifier: String {
        "GraticuleWorkspace.\(id.uuidString)"
    }

    @Published var datasets: [DatasetMeta] = []
    @Published var sessions: [UUID: PlotSession] = [:]
    @Published var sessionOrder: [UUID] = []
    @Published var activeSessionID: UUID?
    @Published var pendingLaunchURLs: [URL] = []
    @Published var serverInfo: ServerInfo?
    @Published var backendError: String?
    @Published var cnBorderStatus: CNBorderStatus?
    @Published var isDownloadingCNBorder = false
    @Published var cnBorderError: String?
    @Published var remoteConnection: RemoteConnectionConfig?
    @Published var localRootDir: String?
    @Published var lastBrowsedDir: String?
    @Published var showRemoteConnectSheet = false
    @Published var revealFilesBrowserToken: Int = 0
    @Published var isConnectingRemote = false
    @Published var remoteStatusMessage: String?
    @Published var remoteConnectError: String?
    var isCLIAttachedBackend = false
    var pendingCloseDecision: RemoteCloseBehavior?

    static func defaultLocalRootDir() -> String {
        let fm = FileManager.default
        if let saved = UserDefaults.standard.string(forKey: "Graticule.lastLocalRootDir"),
           !saved.isEmpty {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: saved, isDirectory: &isDir), isDir.boolValue {
                return saved
            }
        }
        return fm.homeDirectoryForCurrentUser.path
    }

    var needsCloseConfirmation: Bool {
        (remoteConnection != nil || isCLIAttachedBackend) && sessionOrder.count <= 1
    }

    func chooseLocalRootFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Choose Folder"
        panel.prompt = "Open"
        if let current = localRootDir, !current.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        localRootDir = url.path
        lastBrowsedDir = url.path
        UserDefaults.standard.set(url.path, forKey: "Graticule.lastLocalRootDir")
    }

    var browseRootDir: String? {
        remoteConnection?.rootDir ?? localRootDir
    }

    var browserPersistenceKey: String? {
        if let remote = remoteConnection {
            return "Graticule.lastDir.\(remote.label)"
        }
        if let localRoot = localRootDir, !localRoot.isEmpty {
            return "Graticule.lastDir.local.\(localRoot)"
        }
        return nil
    }

    func resolvedInitialBrowseDir() -> String? {
        guard let root = browseRootDir, !root.isEmpty else { return nil }
        let normalizedRoot = URL(fileURLWithPath: root).standardizedFileURL.path
        func isInsideRoot(_ candidate: String) -> Bool {
            let norm = URL(fileURLWithPath: candidate).standardizedFileURL.path
            return norm == normalizedRoot || norm.hasPrefix(normalizedRoot.hasSuffix("/") ? normalizedRoot : "\(normalizedRoot)/")
        }
        if let mem = lastBrowsedDir, isInsideRoot(mem) {
            return mem
        }
        if let key = browserPersistenceKey,
           let saved = UserDefaults.standard.string(forKey: key),
           isInsideRoot(saved) {
            lastBrowsedDir = saved
            return saved
        }
        return root
    }

    func rememberBrowsedDir(_ dir: String) {
        let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastBrowsedDir = trimmed
        if let key = browserPersistenceKey {
            UserDefaults.standard.set(trimmed, forKey: key)
        }
    }

    var openWindowHandler: ((UUID) -> Void)?
    private var tabWindows: [UUID: NSWindow] = [:]
    private var didStartBackend = false
    private var envCancellable: AnyCancellable?

    init(
        id: UUID = UUID(),
        environment: BackendEnvironment = .shared,
        rpc: RPCClient = RPCClient(),
        isPrimaryLocal: Bool = false,
        ownsRPC: Bool = true
    ) {
        self.id = id
        self.environment = environment
        self.rpc = rpc
        self.isPrimaryLocal = isPrimaryLocal
        self.ownsRPC = ownsRPC
        self.localRootDir = Self.defaultLocalRootDir()
        self.envCancellable = environment.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated {
                self?.objectWillChange.send()
            }
        }
    }

    static func parseRemoteURL(_ rawURL: String, tokenOverride: String) throws -> (baseURL: URL, token: String?, webURL: URL, label: String) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme, scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw RPCError.invalidResponse("Invalid server URL. Expected http://host:port/?token=...")
        }
        let urlToken = components.queryItems?.first(where: { $0.name == "token" })?.value
        let overrideToken = tokenOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedToken = overrideToken.isEmpty ? urlToken : overrideToken
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let baseURL = components.url else {
            throw RPCError.invalidResponse("Could not normalize remote server URL.")
        }
        let webURL: URL = {
            if let resolvedToken, !resolvedToken.isEmpty,
               var wc = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
                wc.queryItems = [URLQueryItem(name: "token", value: resolvedToken)]
                if let built = wc.url { return built }
            }
            return baseURL
        }()
        let label = components.port.map { "\(host):\($0)" } ?? host
        return (baseURL, resolvedToken, webURL, label)
    }

    func ensureBackendConfigured() async {
        if didStartBackend { return }
        didStartBackend = true
        if remoteConnection == nil && ownsRPC {
            await rpc.configure(
                pythonPath: environment.resolvedPythonPath,
                gmtPath: environment.resolvedGMTPath,
                sourceRoot: environment.resolvedSourceRoot
            )
        }
        await pingBackend()
        await refreshCNBorderStatus()
    }

    func restartBackend() async {
        if remoteConnection != nil {
            await disconnectRemote()
            return
        }
        if ownsRPC {
            await rpc.restart(
                pythonPath: environment.resolvedPythonPath,
                gmtPath: environment.resolvedGMTPath,
                sourceRoot: environment.resolvedSourceRoot
            )
        }
        didStartBackend = true
        await pingBackend()
        await refreshCNBorderStatus()
    }

    @discardableResult
    func connectSSH(profile: SSHProfile) async -> Bool {
        guard !isConnectingRemote else { return false }
        guard let sourceRoot = environment.resolvedSourceRoot else {
            remoteConnectError = SSHTunnelError.missingSourceRoot.localizedDescription
            return false
        }
        isConnectingRemote = true
        remoteConnectError = nil
        remoteStatusMessage = "Preparing SSH connection…"
        defer {
            isConnectingRemote = false
            remoteStatusMessage = nil
        }
        do {
            let config = try await sshManager.connect(profile: profile, sourceRoot: sourceRoot) { [weak self] msg in
                self?.remoteStatusMessage = msg
            }
            await activateRemote(config)
            return true
        } catch {
            remoteConnectError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func connectRemoteURL(rawURL: String, token: String) async -> Bool {
        guard !isConnectingRemote else { return false }
        isConnectingRemote = true
        remoteConnectError = nil
        remoteStatusMessage = "Connecting to remote server…"
        defer {
            isConnectingRemote = false
            remoteStatusMessage = nil
        }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme, scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            remoteConnectError = "Invalid server URL. Expected http://host:port/?token=..."
            return false
        }
        let urlToken = components.queryItems?.first(where: { $0.name == "token" })?.value
        let overrideToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedToken = overrideToken.isEmpty ? urlToken : overrideToken
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let baseURL = components.url else {
            remoteConnectError = "Could not normalize remote server URL."
            return false
        }
        let webURL: URL = {
            if let resolvedToken, !resolvedToken.isEmpty,
               var wc = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
                wc.queryItems = [URLQueryItem(name: "token", value: resolvedToken)]
                if let built = wc.url { return built }
            }
            return baseURL
        }()
        let label = components.port.map { "\(host):\($0)" } ?? host
        let probe = RemoteConnectionConfig(
            baseURL: baseURL,
            token: resolvedToken,
            label: label,
            rootDir: "",
            webURL: webURL,
            isSSHManaged: false,
            sshHost: nil,
            remotePID: nil
        )
        await rpc.configureRemote(probe)
        do {
            let listing = try await rpc.listRemoteDirectory(path: nil)
            let finalConfig = RemoteConnectionConfig(
                baseURL: baseURL,
                token: resolvedToken,
                label: label,
                rootDir: listing.rootDir,
                webURL: webURL,
                isSSHManaged: false,
                sshHost: nil,
                remotePID: nil
            )
            await activateRemote(finalConfig)
            return true
        } catch {
            await rpc.clearRemote()
            await rpc.configure(
                pythonPath: environment.resolvedPythonPath,
                gmtPath: environment.resolvedGMTPath,
                sourceRoot: environment.resolvedSourceRoot
            )
            remoteConnectError = error.localizedDescription
            return false
        }
    }

    func attachLocalHTTPServer(_ config: RemoteConnectionConfig) async {
        remoteConnection = nil
        didStartBackend = true
        await rpc.configureRemote(config)
        await pingBackend()
        await refreshCNBorderStatus()
    }

    func activateRemote(_ config: RemoteConnectionConfig, showBrowser: Bool = false) async {
        resetLoadedDatasetsForBackendSwitch()
        localRootDir = nil
        remoteConnection = config
        didStartBackend = true
        await rpc.configureRemote(config)
        await pingBackend()
        await refreshCNBorderStatus()
        if showBrowser { revealFilesBrowserToken &+= 1 }
    }

    func disconnectRemote() async {
        resetLoadedDatasetsForBackendSwitch()
        let wasSSHManaged = remoteConnection?.isSSHManaged == true
        if wasSSHManaged {
            await sshManager.disconnect()
        }
        if ownsRPC {
            await rpc.clearRemote()
        }
        remoteConnection = nil
        remoteConnectError = nil
        remoteStatusMessage = nil
        if isPrimaryLocal {
            await rpc.configure(
                pythonPath: environment.resolvedPythonPath,
                gmtPath: environment.resolvedGMTPath,
                sourceRoot: environment.resolvedSourceRoot
            )
            didStartBackend = true
            await pingBackend()
            await refreshCNBorderStatus()
        } else {
            for sid in sessionOrder {
                sessions[sid]?.window?.close()
            }
        }
    }

    private func resetLoadedDatasetsForBackendSwitch() {
        let allPaths = Set(datasets.map(\.filePath))
        closeDatasets(paths: allPaths)
    }

    func refreshCNBorderStatus() async {
        do {
            cnBorderStatus = try await rpc.cnBorderStatus(explicitDir: environment.cnBorderDirOverride)
            cnBorderError = nil
        } catch {
            cnBorderStatus = nil
        }
    }

    func downloadCNBorder(reRenderSessionID: UUID? = nil) async {
        guard !isDownloadingCNBorder else { return }
        isDownloadingCNBorder = true
        cnBorderError = nil
        defer { isDownloadingCNBorder = false }
        do {
            let dest = environment.cnBorderDirOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            var zipURL = URL(string: "https://github.com/gmt-china/china-geospatial-data/releases/latest/download/china-geospatial-data-UTF8.zip")!
            let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.9.0"
            let userAgent = "Graticule/\(appVer)"

            var apiReq = URLRequest(url: URL(string: "https://api.github.com/repos/gmt-china/china-geospatial-data/releases/latest")!)
            apiReq.timeoutInterval = 20
            apiReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            if let (apiData, apiResp) = try? await URLSession.shared.data(for: apiReq),
               let httpResp = apiResp as? HTTPURLResponse,
               (200...299).contains(httpResp.statusCode),
               let json = try? JSONSerialization.jsonObject(with: apiData) as? [String: Any],
               let assets = json["assets"] as? [[String: Any]] {
                for asset in assets {
                    if let name = asset["name"] as? String, name.hasSuffix("UTF8.zip"),
                       let urlStr = asset["browser_download_url"] as? String,
                       let resolved = URL(string: urlStr) {
                        zipURL = resolved
                        break
                    }
                }
            }

            var zipReq = URLRequest(url: zipURL)
            zipReq.timeoutInterval = 120
            zipReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            let (downloadedTempURL, downloadResp) = try await URLSession.shared.download(for: zipReq)
            if let httpResp = downloadResp as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) {
                try? FileManager.default.removeItem(at: downloadedTempURL)
                throw NSError(
                    domain: "Graticule.CNBorder",
                    code: httpResp.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResp.statusCode) downloading \(zipURL.lastPathComponent)"]
                )
            }

            let stagedZip = FileManager.default.temporaryDirectory
                .appendingPathComponent("cn-border-\(UUID().uuidString).zip")
            try FileManager.default.copyItem(at: downloadedTempURL, to: stagedZip)
            try? FileManager.default.removeItem(at: downloadedTempURL)
            defer { try? FileManager.default.removeItem(at: stagedZip) }

            let status = try await rpc.installCNBorder(destDir: dest.isEmpty ? nil : dest, zipPath: stagedZip.path)
            cnBorderStatus = status
            if let sid = reRenderSessionID, let s = sessions[sid], s.config != nil {
                s.config?.cnBorderDir = dest
                await s.renderNow()
            }
        } catch {
            cnBorderError = error.localizedDescription
            if let sid = reRenderSessionID, let s = sessions[sid] {
                s.errorMessage = "CN-border download failed: \(error.localizedDescription)"
            }
        }
    }

    func importCNBorderZip(reRenderSessionID: UUID? = nil) async {
        guard !isDownloadingCNBorder else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        panel.prompt = "Import"
        panel.message = "Select china-geospatial-data-UTF8.zip containing CN-border .gmt files."
        guard panel.runModal() == .OK, let zipURL = panel.url else { return }

        isDownloadingCNBorder = true
        cnBorderError = nil
        defer { isDownloadingCNBorder = false }
        do {
            let dest = environment.cnBorderDirOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            let status = try await rpc.installCNBorder(destDir: dest.isEmpty ? nil : dest, zipPath: zipURL.path)
            cnBorderStatus = status
            if let sid = reRenderSessionID, let s = sessions[sid], s.config != nil {
                s.config?.cnBorderDir = dest
                await s.renderNow()
            }
        } catch {
            cnBorderError = error.localizedDescription
            if let sid = reRenderSessionID, let s = sessions[sid] {
                s.errorMessage = "CN-border import failed: \(error.localizedDescription)"
            }
        }
    }

    func pingBackend() async {
        do {
            let info = try await rpc.ping()
            serverInfo = info
            if info.gsBin == nil {
                backendError = "Ghostscript (gs) not found in PATH. Install Ghostscript or check Settings (⌘,)."
            } else {
                backendError = nil
            }
        } catch {
            serverInfo = nil
            backendError = error.localizedDescription
        }
    }

    func createOrClaimInitialSessionID() -> UUID {
        if let existing = sessionOrder.first(where: { sessions[$0] != nil }) {
            return existing
        }
        let session = PlotSession(workspace: self)
        sessions[session.id] = session
        sessionOrder.append(session.id)
        activeSessionID = session.id
        return session.id
    }

    func session(for id: UUID) -> PlotSession {
        if let existing = sessions[id] {
            existing.attach(workspace: self)
            return existing
        }
        let created = PlotSession(id: id, workspace: self)
        sessions[id] = created
        if !sessionOrder.contains(id) {
            sessionOrder.append(id)
        }
        activeSessionID = id
        AppWorkspaceRegistry.shared.registerSession(id, for: self)
        return created
    }

    func unregisterSession(id: UUID) {
        sessions[id]?.invalidatePreview()
        tabWindows.removeValue(forKey: id)
        sessions.removeValue(forKey: id)
        sessionOrder.removeAll { $0 == id }
        AppWorkspaceRegistry.shared.unregisterSession(id)
        if activeSessionID == id {
            activeSessionID = sessionOrder.last
        }
        AppWorkspaceRegistry.shared.releaseWorkspaceIfEmpty(self)
    }

    @discardableResult
    func openWorkspace(_ destination: WorkspaceDestination = .preferred, from parentWindow: NSWindow? = nil) -> PlotSession {
        let source = parentWindow?.tabbingIdentifier == tabbingIdentifier
            ? parentWindow : activeSessionID.flatMap { sessions[$0]?.window }
        let session = session(for: UUID())
        // Only Sonoma and later can bridge the SwiftUI toolbar into a hosted tab.
        if #available(macOS 14.0, *), destination == .tab, let source {
            let parent = source.tabGroup?.selectedWindow ?? source
            let window = WorkspaceWindowView.makeTab(for: session, in: self, parent: parent)
            tabWindows[session.id] = window
            parent.addTabbedWindow(window, ordered: .above)
            window.makeKeyAndOrderFront(nil)
        } else {
            (openWindowHandler ?? AppWorkspaceRegistry.shared.openWindowHandler)?(session.id)
        }
        return session
    }

    func dataset(for path: String?) -> DatasetMeta? {
        guard let path else { return nil }
        return datasets.first { $0.filePath == path }
    }

    func variable(named name: String?, inDataset path: String?) -> VarMeta? {
        guard let name, let ds = dataset(for: path) else { return nil }
        return ds.variables.first { $0.name == name }
    }

    func handleIncomingURLs(_ urls: [URL]) {
        let valid = urls.filter(\.isFileURL)
        guard !valid.isEmpty else { return }
        if openWindowHandler == nil || sessionOrder.isEmpty {
            for url in valid.map(\.standardizedFileURL) where !pendingLaunchURLs.contains(url) {
                pendingLaunchURLs.append(url)
            }
            return
        }
        Task {
            await openFiles(valid)
        }
    }

    func flushPendingLaunchURLsIfReady() {
        guard openWindowHandler != nil, !pendingLaunchURLs.isEmpty else { return }
        let urls = pendingLaunchURLs
        pendingLaunchURLs.removeAll()
        Task {
            await openFiles(urls)
        }
    }

    func openFileDialog(in sessionID: UUID? = nil) {
        if remoteConnection != nil {
            if let sessionID { activeSessionID = sessionID }
            revealFilesBrowserToken &+= 1
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.title = "Open Datasets"
        panel.message = "Select NetCDF, HDF, or GMT Grid files"
        panel.allowedContentTypes = FileAssociationManager.supportedExtensions.compactMap {
            FileAssociationManager.utType(forExtension: $0)
        }
        if let dir = localRootDir, !dir.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: dir, isDirectory: true)
        }
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task {
            await openFiles(urls, preferredSessionID: sessionID)
        }
    }

    func openRemotePaths(_ paths: [String], preferredSessionID: UUID? = nil) async {
        await ensureBackendConfigured()
        await openDatasetPaths(paths, recordRecents: false, preferredSessionID: preferredSessionID, isDrop: false)
    }

    func openFiles(_ urls: [URL], preferredSessionID: UUID? = nil, isDrop: Bool = false) async {
        if remoteConnection != nil {
            revealFilesBrowserToken &+= 1
            return
        }
        await ensureBackendConfigured()
        let paths = urls.map { $0.standardizedFileURL.path }
        await openDatasetPaths(paths, recordRecents: true, preferredSessionID: preferredSessionID, isDrop: isDrop)
    }

    private func openDatasetPaths(
        _ paths: [String],
        recordRecents: Bool,
        preferredSessionID: UUID? = nil,
        isDrop: Bool = false
    ) async {
        for (index, rawPath) in paths.enumerated() {
            if recordRecents {
                NSDocumentController.shared.noteNewRecentDocumentURL(URL(fileURLWithPath: rawPath))
            }
            let displayName = URL(fileURLWithPath: rawPath).lastPathComponent
            do {
                let meta: DatasetMeta
                if let existing = datasets.first(where: { $0.filePath == rawPath }) {
                    meta = existing
                } else {
                    meta = try await rpc.openDataset(path: rawPath)
                    if dataset(for: meta.filePath) == nil {
                        datasets.append(meta)
                    }
                }

                let targetSession: PlotSession
                if isDrop {
                    // The drop belongs to the receiving workspace even if focus changed
                    // while reading metadata. Only an empty workspace can auto-plot a drop.
                    guard let sid = preferredSessionID, let current = sessions[sid],
                          current.datasetPath == nil, current.currentRender == nil,
                          current.inspectedTarget == nil else { continue }
                    targetSession = current
                } else if index == 0,
                          let sid = preferredSessionID ?? activeSessionID,
                          let current = sessions[sid],
                          current.datasetPath == nil {
                    targetSession = current
                } else if index == 0,
                          let sid = preferredSessionID,
                          let current = sessions[sid],
                          paths.count == 1,
                          current.datasetPath == meta.filePath {
                    targetSession = current
                } else {
                    targetSession = openWorkspace(from: preferredSessionID.flatMap { sessions[$0]?.window })
                }

                let shouldAutoPlot: Bool = {
                    switch environment.datasetOpenBehavior {
                    case .alwaysPlot:
                        return !meta.plotableVariables.isEmpty
                    case .smart:
                        return meta.plotableVariables.count == 1
                    case .inspectOnly:
                        return false
                    }
                }()

                if shouldAutoPlot, let firstVar = meta.plotableVariables.first {
                    await selectVariable(
                        datasetPath: meta.filePath,
                        varName: firstVar.name,
                        inSession: targetSession.id,
                        openInNewWorkspace: false
                    )
                } else {
                    targetSession.inspectedTarget = .dataset(meta.filePath)
                    targetSession.selectedInspectorTab = .info
                    if targetSession.currentRender == nil {
                        targetSession.datasetPath = nil
                        targetSession.variableName = nil
                        targetSession.config = nil
                        targetSession.hoverGrid = nil
                        targetSession.regionHistory = RegionHistoryStack()
                    }
                    if meta.plotableVariables.isEmpty {
                        targetSession.statusText = "No plottable grid or track found. See Info for details."
                    } else {
                        let n = meta.plotableVariables.count
                        targetSession.statusText = "\(n) plottable variable\(n == 1 ? "" : "s") · Double-click to plot"
                    }
                }
            } catch {
                if let sid = preferredSessionID ?? activeSessionID, let session = sessions[sid] {
                    session.errorMessage = "Failed to open \(displayName): \(error.localizedDescription)"
                } else {
                    backendError = error.localizedDescription
                }
            }
        }
    }

    func inspectDataset(path: String, inSession sessionID: UUID, switchToInfoTab: Bool = true) {
        let target = session(for: sessionID)
        let nextTarget: InspectTarget = .dataset(path)
        if target.inspectedTarget != nextTarget {
            target.inspectedTarget = nextTarget
        }
        if switchToInfoTab && target.selectedInspectorTab != .info {
            target.selectedInspectorTab = .info
        }
    }

    func inspectGroup(datasetPath: String, isPlotable: Bool, groupPath: String, inSession sessionID: UUID, switchToInfoTab: Bool = true) {
        let target = session(for: sessionID)
        let nextTarget: InspectTarget = .group(datasetPath: datasetPath, isPlotable: isPlotable, groupPath: groupPath)
        if target.inspectedTarget != nextTarget {
            target.inspectedTarget = nextTarget
        }
        if switchToInfoTab && target.selectedInspectorTab != .info {
            target.selectedInspectorTab = .info
        }
    }

    func inspectVariable(datasetPath: String, varName: String, inSession sessionID: UUID, switchToInfoTab: Bool = true) {
        let target = session(for: sessionID)
        let nextTarget: InspectTarget = .variable(datasetPath: datasetPath, variableName: varName)
        if target.inspectedTarget != nextTarget {
            target.inspectedTarget = nextTarget
        }
        if switchToInfoTab && target.selectedInspectorTab != .info {
            target.selectedInspectorTab = .info
        }
    }

    func openStructureSheet(datasetPath: String, inSession sessionID: UUID) {
        let target = session(for: sessionID)
        target.structureSheetDatasetPath = datasetPath
    }

    func selectVariable(
        datasetPath: String,
        varName: String,
        inSession sessionID: UUID,
        openInNewWorkspace: Bool
    ) async {
        guard let ds = dataset(for: datasetPath),
              let variable = ds.variables.first(where: { $0.name == varName }) else {
            return
        }

        let target: PlotSession = openInNewWorkspace ? openWorkspace(from: sessions[sessionID]?.window) : session(for: sessionID)
        target.inspectedTarget = .variable(datasetPath: ds.filePath, variableName: variable.name)

        guard variable.isPlottable else {
            target.selectedInspectorTab = .info
            target.statusText = variable.unsupportedReason.isEmpty ? "Select a numeric grid or track variable." : variable.unsupportedReason
            return
        }

        target.invalidatePreview()
        target.datasetPath = ds.filePath
        target.variableName = variable.name

        if target.selectedInspectorTab == .info {
            target.selectedInspectorTab = .map
        }

        var cfg = PlotConfig.defaultConfig(
            for: variable,
            dataset: ds,
            previewLOD: environment.defaultPreviewLOD,
            previewDPI: environment.defaultPreviewDPI
        )
        if let old = target.config,
           let previous = self.variable(named: old.variableName, inDataset: old.sourcePath) {
            cfg.inheritStyle(from: old, previous: previous, next: variable)
        }
        cfg.cnBorderDir = environment.cnBorderDirOverride

        if variable.isGeographic {
            if let options = try? await rpc.recommendProjections(
                region: cfg.region,
                varName: variable.name,
                varAttrs: variable.attrsDictionary,
                isGeographic: true,
                isTrack: variable.isTrack
            ) {
                guard target.datasetPath == ds.filePath, target.variableName == variable.name,
                      sessions[target.id] === target else { return }
                target.recommendedProjections = options
                if let first = options.first {
                    cfg.projection = first.code
                }
            }
        } else {
            target.recommendedProjections = [ProjectionOption(label: "Cartesian linear", code: "X16c/10c", category: "Linear")]
            cfg.projection = "X16c/10c"
            cfg.projectionMode = "manual"
        }

        guard target.datasetPath == ds.filePath, target.variableName == variable.name,
              sessions[target.id] === target else { return }
        target.config = cfg
        target.regionHistory.reset(root: RegionEntry(
            label: "Full Extent",
            region: cfg.region,
            projection: cfg.projection,
            projectionMode: cfg.projectionMode,
            title: cfg.title
        ))
        await target.renderNow()
    }

    func applySubregion(
        inSession sessionID: UUID,
        region: [Double],
        label: String? = nil,
        explicitProjection: String? = nil,
        openInNewWorkspace: Bool
    ) async {
        let source = session(for: sessionID)
        guard var baseConfig = source.config, region.count == 4 else { return }

        let varMeta = variable(named: baseConfig.variableName, inDataset: baseConfig.sourcePath)
        var nextProjection = baseConfig.projection
        var nextMode = baseConfig.projectionMode

        if let explicitProjection {
            nextProjection = explicitProjection
            nextMode = "manual"
        } else if baseConfig.projectionMode == "auto" || baseConfig.projection == "IntMollOcean" {
            if baseConfig.isGeographic {
                if let options = try? await rpc.recommendProjections(
                    region: region,
                    varName: baseConfig.variableName,
                    varAttrs: varMeta?.attrsDictionary ?? ["description": baseConfig.variableDescription],
                    isGeographic: true,
                    isTrack: varMeta?.isTrack == true
                ), let first = options.first {
                    nextProjection = first.code
                }
                nextMode = "auto"
            } else {
                nextProjection = "X16c/10c"
                nextMode = "manual"
            }
        }

        let entryLabel = label ?? RegionEntry.formatRegionLabel(region, isGeographic: baseConfig.isGeographic)
        let titleBase = varMeta?.displayTitle ?? baseConfig.variableName
        let nextTitle = "\(titleBase) [\(entryLabel)]"

        baseConfig.region = region
        baseConfig.projection = nextProjection
        baseConfig.projectionMode = nextMode
        baseConfig.title = nextTitle

        if openInNewWorkspace {
            let newSession = openWorkspace(from: source.window)
            newSession.datasetPath = source.datasetPath
            newSession.variableName = source.variableName
            newSession.config = baseConfig
            let rootEntry: RegionEntry = {
                if let first = source.regionHistory.entries.first {
                    return RegionEntry(
                        label: first.label,
                        region: first.region,
                        projection: first.projection,
                        projectionMode: first.projectionMode,
                        title: first.title
                    )
                }
                let fullRegion: [Double]? = {
                    if let x = varMeta?.xRange, let y = varMeta?.yRange, x.count == 2, y.count == 2 {
                        return [x[0], x[1], y[0], y[1]]
                    }
                    return nil
                }()
                return RegionEntry(
                    label: "Full Extent",
                    region: fullRegion,
                    projection: baseConfig.projection,
                    projectionMode: baseConfig.projectionMode,
                    title: titleBase
                )
            }()
            newSession.regionHistory.reset(root: rootEntry)
            newSession.regionHistory.push(RegionEntry(
                label: entryLabel,
                region: region,
                projection: nextProjection,
                projectionMode: nextMode,
                title: nextTitle
            ))
            await newSession.refreshRecommendations()
            await newSession.renderNow()
        } else {
            source.invalidatePreview()
            source.config = baseConfig
            source.regionHistory.push(RegionEntry(
                label: entryLabel,
                region: region,
                projection: nextProjection,
                projectionMode: nextMode,
                title: nextTitle
            ))
            await source.refreshRecommendations()
            await source.renderNow()
        }
    }

    func handleBoxSelection(
        inSession sessionID: UUID,
        u0: Double,
        v0: Double,
        u1: Double,
        v1: Double,
        forceNewWorkspace: Bool,
        exact: Bool = false
    ) async {
        let source = session(for: sessionID)
        guard let render = source.currentRender,
              let region = render.resolvedConfig.region,
              let dims = render.dimsCm else {
            source.statusText = "Render a plot before selecting a region."
            return
        }
        do {
            let selected = try await rpc.selectionRegion(
                u0: u0,
                v0: v0,
                u1: u1,
                v1: v1,
                region: region,
                projection: render.resolvedConfig.projection,
                dimsCm: dims,
                gmtConf: render.resolvedConfig.gmtConf,
                exact: exact
            )
            guard let selected else {
                source.statusText = "Selection contains no valid map area."
                return
            }
            source.interactionMode = .pan
            let newWorkspace = forceNewWorkspace || environment.boxSelectOpensNewWorkspace
            await applySubregion(inSession: sessionID, region: selected, openInNewWorkspace: newWorkspace)
        } catch {
            source.errorMessage = error.localizedDescription
        }
    }

    func quickExportImage(for sessionID: UUID) {
        let target = session(for: sessionID)
        guard let render = target.currentRender,
              FileManager.default.fileExists(atPath: render.imagePath) else {
            target.statusText = "Render a plot before exporting."
            return
        }
        let baseName = target.config?.exportName ?? "map"
        let panel = NSSavePanel()
        panel.title = "Quick Export Current Image"
        panel.message = "Saves the currently displayed rendered image instantly without re-rendering."
        panel.nameFieldStringValue = "\(baseName).png"
        panel.allowedContentTypes = [.png, .jpeg, .tiff]
        panel.allowsOtherFileTypes = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try QuickImageExporter.exportPreviewImage(from: render.imagePath, to: url)
            target.statusText = "Saved \(url.lastPathComponent) (current preview)"
        } catch {
            target.errorMessage = "Quick export failed: \(error.localizedDescription)"
        }
    }

    func copyCurrentImage(for sessionID: UUID) {
        let target = session(for: sessionID)
        guard let render = target.currentRender,
              FileManager.default.fileExists(atPath: render.imagePath) else {
            target.statusText = "Render a plot before copying."
            return
        }
        do {
            if try QuickImageExporter.copyImageToPasteboard(from: render.imagePath) {
                target.statusText = "Copied current image to clipboard"
            } else {
                target.errorMessage = "Copy failed: could not write image to clipboard."
            }
        } catch {
            target.errorMessage = "Copy failed: \(error.localizedDescription)"
        }
    }

    func exportImage(for sessionID: UUID) {
        let target = session(for: sessionID)
        guard let cfg = target.config else { return }
        let panel = NSSavePanel()
        panel.title = "Export Publication Image"
        panel.nameFieldStringValue = "\(cfg.exportName).png"
        panel.allowedContentTypes = [.png, .pdf, .svg, .tiff]
        panel.allowsOtherFileTypes = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        var exportConfig = cfg
        exportConfig.preview = false
        exportConfig.dpi = max(300, cfg.dpi)
        target.statusText = "Exporting \(url.lastPathComponent)…"

        Task {
            do {
                _ = try await rpc.render(
                    config: exportConfig,
                    outputPath: url.path,
                    isExport: true,
                    includeHover: false
                )
                target.statusText = "Exported \(url.lastPathComponent)"
            } catch {
                target.errorMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    func exportScript(for sessionID: UUID, editedScript: String? = nil) {
        let target = session(for: sessionID)
        guard let cfg = target.config else { return }
        let panel = NSSavePanel()
        panel.title = "Export GMT Bash Script"
        panel.nameFieldStringValue = "\(cfg.exportName).sh"
        panel.allowedContentTypes = [.shellScript]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task {
            do {
                let script: String
                if let editedScript {
                    script = editedScript
                } else {
                    script = try await rpc.generateScript(config: cfg, outputFilename: "\(cfg.exportName).png")
                }
                try script.write(to: url, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
                target.statusText = "Saved script \(url.lastPathComponent)"
            } catch {
                target.errorMessage = "Failed to export script: \(error.localizedDescription)"
            }
        }
    }

    func closeDatasets(paths: Set<String>) {
        guard !paths.isEmpty else { return }
        datasets.removeAll { paths.contains($0.filePath) }
        for sid in sessionOrder {
            guard let s = sessions[sid] else { continue }
            if let path = s.inspectedTarget?.datasetPath, paths.contains(path) {
                s.inspectedTarget = nil
            }
            if let path = s.structureSheetDatasetPath, paths.contains(path) {
                s.structureSheetDatasetPath = nil
            }
            if let path = s.datasetPath, paths.contains(path) {
                s.invalidatePreview()
                s.datasetPath = nil
                s.variableName = nil
                s.config = nil
                s.selectedInspectorTab = .info
                s.currentRender = nil
                s.hoverGrid = nil
                s.regionHistory = RegionHistoryStack()
                s.statusText = "Dataset closed"
            }
        }
    }
}
