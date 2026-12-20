import AppKit
import Combine
import Foundation
import ImageIO
import UniformTypeIdentifiers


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

