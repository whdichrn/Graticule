import AppKit
import Combine
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum QuickImageExporter {
    enum ExportError: LocalizedError {
        case missingSourceImage
        case unsupportedFormat(String)
        case encodingFailed(String)

        var errorDescription: String? {
            switch self {
            case .missingSourceImage:
                return "Current rendered image is no longer available."
            case .unsupportedFormat(let ext):
                return "Unsupported quick export format: .\(ext)"
            case .encodingFailed(let reason):
                return "Image encoding failed: \(reason)"
            }
        }
    }

    static func exportPreviewImage(from sourcePath: String, to destinationURL: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcePath) else {
            throw ExportError.missingSourceImage
        }
        let ext = destinationURL.pathExtension.lowercased()
        if ext.isEmpty || ext == "png" {
            let data = try Data(contentsOf: URL(fileURLWithPath: sourcePath))
            try data.write(to: destinationURL, options: .atomic)
            return
        }
        let targetType: UTType
        switch ext {
        case "jpg", "jpeg":
            targetType = .jpeg
        case "tif", "tiff":
            targetType = .tiff
        default:
            throw ExportError.unsupportedFormat(ext)
        }
        let srcURL = URL(fileURLWithPath: sourcePath)
        guard let source = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ExportError.encodingFailed("Could not read rendered PNG.")
        }
        guard let dest = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            targetType.identifier as CFString,
            1,
            nil
        ) else {
            throw ExportError.encodingFailed("Could not create destination image.")
        }
        let props: CFDictionary? = (targetType == .jpeg)
            ? [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
            : nil
        CGImageDestinationAddImage(dest, cgImage, props)
        guard CGImageDestinationFinalize(dest) else {
            throw ExportError.encodingFailed("Failed to finalize \(ext.uppercased()) output.")
        }
    }

    static func copyImageToPasteboard(from sourcePath: String) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcePath) else {
            throw ExportError.missingSourceImage
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: sourcePath))
        guard let image = NSImage(data: data) else {
            throw ExportError.encodingFailed("Could not decode rendered image.")
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        if let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        return pb.writeObjects([item])
    }
}

enum WorkspaceDestination {
    case window, tab

    static var preferred: Self {
        if #available(macOS 14.0, *) { return .tab }
        return .window
    }

    var newTitle: String { self == .tab ? "New Tab" : "New Window" }
    var currentTitle: String { self == .tab ? "Current Tab" : "Current Window" }
    var openTitle: String { self == .tab ? "Open in New Tab" : "Open in New Window" }
    var noun: String { self == .tab ? "tab" : "window" }
}

enum InteractionMode: String, CaseIterable, Sendable {
    case pan
    case select
}

/// Mouse motion updates only the readout, not the sidebar or inspector.
@MainActor
final class CanvasReadout: ObservableObject {
    @Published var position: HoverPosition?
    @Published var zoomScale: Double = 1
}

/// Only previews are replaceable. Exports and scripts use their own RPC calls.
@MainActor
final class PreviewQueue {
    private var running = false
    private var pending: (() async -> Void)?

    func submit(_ job: @escaping () async -> Void) async {
        pending = job
        guard !running else { return }
        running = true
        defer { running = false }
        while let next = pending {
            pending = nil
            await next()
        }
    }

    func discardPending() { pending = nil }
}

@MainActor
final class PlotSession: ObservableObject, Identifiable {
    let id: UUID
    @Published var datasetPath: String?
    @Published var variableName: String?
    @Published var inspectedTarget: InspectTarget?
    @Published var structureSheetDatasetPath: String?
    @Published var config: PlotConfig?
    @Published var recommendedProjections: [ProjectionOption] = []
    @Published var regionHistory = RegionHistoryStack()
    @Published var currentRender: RenderResult? {
        didSet { readout.position = nil }
    }
    @Published var hoverGrid: HoverGrid?
    let readout = CanvasReadout()
    @Published var interactionMode: InteractionMode = .pan
    @Published var isRendering: Bool = false
    @Published var errorMessage: String?
    @Published var statusText: String = "Ready"
    @Published var fitRequestToken: Int = 0
    @Published var actualSizeRequestToken: Int = 0
    @Published var selectedInspectorTab: InspectorTab = .info
    weak var window: NSWindow?

    var canvasPixels: [Int]?
    private let previews = PreviewQueue()
    private var debounceTask: Task<Void, Never>?
    private var renderGeneration: Int = 0
    private weak var workspace: WorkspaceManager?

    init(id: UUID = UUID(), workspace: WorkspaceManager? = nil) {
        self.id = id
        self.workspace = workspace
    }

    func attach(workspace: WorkspaceManager) {
        self.workspace = workspace
    }

    func invalidatePreview() {
        debounceTask?.cancel()
        previews.discardPending()
        renderGeneration += 1
        isRendering = false
    }

    func scheduleRender(delayMs: Int = 350) {
        invalidatePreview()
        debounceTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            await self.renderNow()
        }
    }

    func renderNow() async {
        debounceTask?.cancel()
        guard let config else { return }
        renderGeneration += 1
        let generation = renderGeneration
        isRendering = true
        errorMessage = nil
        statusText = "Rendering…"

        await previews.submit { [weak self] in
            await self?.performPreview(config, generation: generation)
        }
    }

    private func performPreview(_ config: PlotConfig, generation myGen: Int) async {
        guard let workspace else { return }
        do {
            let result = try await workspace.rpc.render(config: config, canvasPixels: canvasPixels)
            guard myGen == renderGeneration else { return }
            applyRenderResult(result, styleSignature: config.styleSignature)
        } catch {
            guard myGen == renderGeneration else { return }
            isRendering = false
            // Never show the previous variable under a new title after a failed selection.
            if currentRender?.resolvedConfig.variableName != config.variableName ||
                currentRender?.resolvedConfig.sourcePath != config.sourcePath {
                currentRender = nil
                hoverGrid = nil
            }
            errorMessage = error.localizedDescription
            statusText = "Render failed"
        }
    }

    func applyRenderResult(_ result: RenderResult, styleSignature: String, customMessage: String? = nil) {
        currentRender = result
        hoverGrid = HoverGrid(base64: result.hoverB64, size: result.hoverGridSize)
        if var cfg = config {
            cfg.region = result.resolvedConfig.region
            cfg.projection = result.resolvedConfig.projection
            self.config = cfg
        }
        regionHistory.updateCurrentRender(result, styleSignature: styleSignature)
        isRendering = false
        errorMessage = nil
        if let result = currentRender, customMessage == nil {
            let suffix = result.executedOn == "slurm" ? " (Slurm)" : ""
            statusText = String(format: "Rendered in %.2fs%@", result.elapsedSec, suffix)
        } else {
            statusText = customMessage ?? String(format: "Rendered in %.2fs", result.elapsedSec)
        }
    }

    func refreshRecommendations() async {
        guard let config, let workspace else { return }
        let varMeta = workspace.variable(named: config.variableName, inDataset: config.sourcePath)
        do {
            let options = try await workspace.rpc.recommendProjections(
                region: config.region,
                varName: config.variableName,
                varAttrs: varMeta?.attrsDictionary ?? ["description": config.variableDescription],
                isGeographic: config.isGeographic,
                isTrack: varMeta?.isTrack == true
            )
            guard self.config == config else { return }
            recommendedProjections = options
            if config.projectionMode == "auto", let first = options.first {
                self.config?.projection = first.code
            }
        } catch {
            // Keep existing projections if recommendation lookup fails transiently.
        }
    }

    func resetRegionToFullExtent() async {
        guard let workspace,
              let datasetPath,
              let variableName,
              let varMeta = workspace.variable(named: variableName, inDataset: datasetPath),
              let x = varMeta.xRange,
              let y = varMeta.yRange else {
            return
        }
        invalidatePreview()
        let fullRegion = [x[0], x[1], y[0], y[1]]
        config?.region = fullRegion
        config?.title = varMeta.displayTitle
        await refreshRecommendations()
        if let cfg = config {
            regionHistory.reset(root: RegionEntry(
                label: "Full Extent",
                region: cfg.region,
                projection: cfg.projection,
                projectionMode: cfg.projectionMode,
                title: cfg.title
            ))
        }
        await renderNow()
    }

    func applyHistoryEntry(_ entry: RegionEntry) async {
        guard var cfg = config else { return }
        cfg.region = entry.region
        cfg.projection = entry.projection
        cfg.projectionMode = entry.projectionMode
        cfg.title = entry.title
        invalidatePreview()
        config = cfg
        await refreshRecommendations()

        if let cached = entry.cachedRender,
           entry.cacheStyleSignature == cfg.styleSignature,
           cached.resolvedConfig.projection == config?.projection,
           cached.resolvedConfig.region == config?.region,
           FileManager.default.fileExists(atPath: cached.imagePath) {
            invalidatePreview()
            currentRender = cached
            hoverGrid = HoverGrid(base64: cached.hoverB64, size: cached.hoverGridSize)
            isRendering = false
            errorMessage = nil
            statusText = "Restored from cache"
            return
        }
        await renderNow()
    }

    func navigateBack() async {
        guard let entry = regionHistory.goBack() else { return }
        await applyHistoryEntry(entry)
    }

    func navigateForward() async {
        guard let entry = regionHistory.goForward() else { return }
        await applyHistoryEntry(entry)
    }

    func jumpToHistory(index: Int) async {
        guard let entry = regionHistory.jump(to: index) else { return }
        await applyHistoryEntry(entry)
    }
}

struct CLIHandoffPayload: Decodable, Sendable {
    let baseURL: String
    let token: String?
    let label: String
    let rootDir: String
    let initialFiles: [String]
    let isRemote: Bool
    let sshHost: String?

    init(
        baseURL: String,
        token: String?,
        label: String,
        rootDir: String,
        initialFiles: [String],
        isRemote: Bool,
        sshHost: String? = nil
    ) {
        self.baseURL = baseURL
        self.token = token
        self.label = label
        self.rootDir = rootDir
        self.initialFiles = initialFiles
        self.isRemote = isRemote
        self.sshHost = sshHost
    }

    enum CodingKeys: String, CodingKey {
        case baseURL = "base_url"
        case token
        case label
        case rootDir = "root_dir"
        case initialFiles = "initial_files"
        case isRemote = "is_remote"
        case sshHost = "ssh_host"
    }
}

@MainActor
final class AppWorkspaceRegistry: ObservableObject {
    static let shared = AppWorkspaceRegistry()

    let primaryLocal: WorkspaceManager
    private var workspaces: [UUID: WorkspaceManager] = [:]
    private var sessionToWorkspace: [UUID: UUID] = [:]
    private var pendingHandoffURLs: [URL] = []

    var openWindowHandler: ((UUID) -> Void)? {
        didSet {
            primaryLocal.openWindowHandler = openWindowHandler
            for ws in workspaces.values {
                ws.openWindowHandler = openWindowHandler
            }
        }
    }

    private init() {
        let local = WorkspaceManager(isPrimaryLocal: true, ownsRPC: true)
        self.primaryLocal = local
        self.workspaces[local.id] = local
    }

    func registerSession(_ sessionID: UUID, for workspace: WorkspaceManager) {
        workspaces[workspace.id] = workspace
        sessionToWorkspace[sessionID] = workspace.id
    }

    func unregisterSession(_ sessionID: UUID) {
        sessionToWorkspace.removeValue(forKey: sessionID)
    }

    func workspace(forSession sessionID: UUID) -> WorkspaceManager {
        if let wsID = sessionToWorkspace[sessionID], let ws = workspaces[wsID] {
            return ws
        }
        return primaryLocal
    }

    func activeWorkspace(for window: NSWindow? = NSApp.keyWindow) -> WorkspaceManager {
        if let window {
            for ws in workspaces.values where ws.sessions.values.contains(where: { $0.window === window }) {
                return ws
            }
        }
        if let activeID = primaryLocal.activeSessionID, let ws = workspaces[sessionToWorkspace[activeID] ?? UUID()] {
            return ws
        }
        return primaryLocal
    }

    func activeSessionID(for window: NSWindow? = NSApp.keyWindow, focused: UUID? = nil) -> UUID? {
        if let window {
            for ws in workspaces.values {
                if let match = ws.sessions.values.first(where: { $0.window === window }) {
                    return match.id
                }
            }
        }
        if let focused {
            return focused
        }
        for ws in workspaces.values {
            if let id = ws.activeSessionID {
                return id
            }
        }
        return primaryLocal.sessionOrder.first
    }

    func registerWorkspace(_ workspace: WorkspaceManager) {
        workspace.openWindowHandler = openWindowHandler
        workspaces[workspace.id] = workspace
    }

    func releaseWorkspaceIfEmpty(_ workspace: WorkspaceManager) {
        guard !workspace.isPrimaryLocal, workspace.sessionOrder.isEmpty else { return }
        workspaces.removeValue(forKey: workspace.id)
        if let decision = workspace.pendingCloseDecision {
            workspace.pendingCloseDecision = nil
            if decision == .keepBackend {
                return
            }
        }
        if workspace.remoteConnection != nil || workspace.isCLIAttachedBackend {
            let ssh = workspace.sshManager
            let rpc = workspace.rpc
            let isSSHManaged = workspace.remoteConnection?.isSSHManaged == true
            let ownsRPC = workspace.ownsRPC
            Task {
                await rpc.requestShutdown()
                if isSSHManaged {
                    await ssh.disconnect()
                }
                if ownsRPC {
                    await rpc.clearRemote()
                }
            }
        } else if workspace.ownsRPC {
            let rpc = workspace.rpc
            Task { await rpc.shutdown() }
        }
    }

    @discardableResult
    func openNewLocalWindow() -> PlotSession {
        let ws = WorkspaceManager(rpc: primaryLocal.rpc, isPrimaryLocal: false, ownsRPC: false)
        registerWorkspace(ws)
        return ws.openWorkspace(.window)
    }

    func openRemoteSSHWindow(
        profile: SSHProfile,
        onProgress: @escaping @MainActor (String) -> Void
    ) async throws -> WorkspaceManager {
        guard let sourceRoot = BackendEnvironment.shared.resolvedSourceRoot else {
            throw SSHTunnelError.missingSourceRoot
        }
        let ws = WorkspaceManager(rpc: RPCClient(), isPrimaryLocal: false, ownsRPC: true)
        let config = try await ws.sshManager.connect(profile: profile, sourceRoot: sourceRoot, onProgress: onProgress)
        registerWorkspace(ws)
        await ws.activateRemote(config, showBrowser: false)
        _ = ws.openWorkspace(.window)
        return ws
    }

    func openRemoteURLWindow(rawURL: String, token: String) async throws -> WorkspaceManager {
        let (baseURL, resolvedToken, webURL, label) = try WorkspaceManager.parseRemoteURL(rawURL, tokenOverride: token)
        let ws = WorkspaceManager(rpc: RPCClient(), isPrimaryLocal: false, ownsRPC: true)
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
        await ws.rpc.configureRemote(probe)
        let listing = try await ws.rpc.listRemoteDirectory(path: nil)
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
        registerWorkspace(ws)
        await ws.activateRemote(finalConfig, showBrowser: false)
        _ = ws.openWorkspace(.window)
        return ws
    }

    static func configureWorkspaceForHandoff(_ payload: CLIHandoffPayload, workspace ws: WorkspaceManager) throws -> RemoteConnectionConfig {
        guard let baseURL = URL(string: payload.baseURL) else {
            throw RPCError.invalidResponse("Invalid handoff base_url: \(payload.baseURL)")
        }
        let webURL: URL = {
            if let token = payload.token, !token.isEmpty,
               var wc = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
                wc.queryItems = [URLQueryItem(name: "token", value: token)]
                if let built = wc.url { return built }
            }
            return baseURL
        }()
        let config = RemoteConnectionConfig(
            baseURL: baseURL,
            token: payload.token,
            label: payload.label,
            rootDir: payload.rootDir,
            webURL: webURL,
            isSSHManaged: false,
            sshHost: payload.sshHost,
            remotePID: nil
        )
        if payload.isRemote {
            ws.localRootDir = nil
            ws.remoteConnection = config
            ws.isCLIAttachedBackend = true
        } else {
            ws.remoteConnection = nil
            ws.isCLIAttachedBackend = true
            ws.localRootDir = payload.rootDir
        }
        return config
    }

    static func consumeHandoffURL(_ url: URL) throws -> CLIHandoffPayload {
        guard url.scheme == "graticule",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let handoffPath = components.queryItems?.first(where: { $0.name == "handoff" })?.value,
              !handoffPath.isEmpty else {
            throw RPCError.invalidResponse("Malformed graticule:// handoff URL.")
        }
        let fileURL = URL(fileURLWithPath: handoffPath)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode(CLIHandoffPayload.self, from: data)
    }

    func handleGraticuleURL(_ url: URL) {
        if openWindowHandler == nil {
            pendingHandoffURLs.append(url)
            return
        }
        do {
            let payload = try Self.consumeHandoffURL(url)
            let ws = WorkspaceManager(rpc: RPCClient(), isPrimaryLocal: false, ownsRPC: true)
            let config = try Self.configureWorkspaceForHandoff(payload, workspace: ws)
            registerWorkspace(ws)
            Task {
                if payload.isRemote {
                    await ws.activateRemote(config, showBrowser: false)
                    let session = ws.openWorkspace(.window)
                    if !payload.initialFiles.isEmpty {
                        await ws.openRemotePaths(payload.initialFiles, preferredSessionID: session.id)
                    }
                } else {
                    await ws.attachLocalHTTPServer(config)
                    let session = ws.openWorkspace(.window)
                    if !payload.initialFiles.isEmpty {
                        await ws.openFiles(payload.initialFiles.map { URL(fileURLWithPath: $0) }, preferredSessionID: session.id)
                    }
                }
            }
        } catch {
            primaryLocal.backendError = "Failed to open CLI handoff: \(error.localizedDescription)"
        }
    }

    func flushPendingHandoffsIfReady() {
        guard openWindowHandler != nil, !pendingHandoffURLs.isEmpty else { return }
        let urls = pendingHandoffURLs
        pendingHandoffURLs.removeAll()
        for url in urls {
            handleGraticuleURL(url)
        }
    }

    func handleLocalFileURLs(_ urls: [URL]) {
        let active = activeWorkspace()
        let target = active.remoteConnection == nil ? active : primaryLocal
        target.handleIncomingURLs(urls)
    }

    func terminateAllImmediately() {
        for ws in workspaces.values {
            ws.sshManager.terminateImmediately()
            if ws.ownsRPC {
                ws.rpc.terminateImmediately()
            }
        }
    }
}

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
    @Published var showRemoteFileBrowser = false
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
        showRemoteFileBrowser = showBrowser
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
        showRemoteFileBrowser = false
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
            let userAgent = "Graticule/0.8.3"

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
            showRemoteFileBrowser = true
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
            showRemoteFileBrowser = true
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
