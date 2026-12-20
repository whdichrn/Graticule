import AppKit
import SwiftUI

enum AppCommandKind: Sendable {
    case openDataset
    case quickExportImage
    case copyImage
    case exportImage
    case exportScript
    case openScriptEditor
    case fitWindow
    case actualSize
    case refresh
    case back
    case forward
    case fullExtent
    case toggleInspector
    case panMode
    case selectMode

    func send(to sessionID: UUID) {
        NotificationCenter.default.post(
            name: .graticuleCommand,
            object: nil,
            userInfo: ["sessionID": sessionID, "command": self]
        )
    }
}

extension Notification.Name {
    static let graticuleCommand = Notification.Name("GraticuleCommandNotification")
}

private struct ActiveSessionIDKey: FocusedValueKey {
    typealias Value = UUID
}

extension FocusedValues {
    var activeSessionID: UUID? {
        get { self[ActiveSessionIDKey.self] }
        set { self[ActiveSessionIDKey.self] = newValue }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Group only explicitly requested tabs. Command-N always opens a separate window.
        NSWindow.allowsAutomaticWindowTabbing = false
        let args = Array(CommandLine.arguments.dropFirst())

        if args.contains("--self-check") {
            let env = BackendEnvironment()
            print("Graticule self-check OK")
            print("python=\(env.resolvedPythonPath ?? "missing")")
            print("gmt=\(env.resolvedGMTPath ?? "missing")")
            print("sourceRoot=\(env.resolvedSourceRoot ?? "missing")")
            fflush(stdout)
            exit(0)
        }

        if args.contains("--register-default") {
            let customPath: URL? = {
                if let idx = args.firstIndex(of: "--app-path"), idx + 1 < args.count {
                    return URL(fileURLWithPath: args[idx + 1])
                }
                return nil
            }()
            Task {
                do {
                    let result = try await FileAssociationManager.registerAsDefaultForAll(appURL: customPath)
                    for ext in FileAssociationManager.supportedExtensions {
                        print(".\(ext): \(result[ext] ?? "unknown")")
                    }
                    fflush(stdout)
                    exit(0)
                } catch {
                    fputs("Registration failed: \(error.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 10))
            exit(1)
        }

        let fileURLs = args
            .filter { !$0.hasPrefix("-") && !$0.hasPrefix("graticule://") }
            .map { URL(fileURLWithPath: $0).standardizedFileURL }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        AppWorkspaceRegistry.shared.handleLocalFileURLs(fileURLs)
        for raw in args where raw.hasPrefix("graticule://") {
            if let url = URL(string: raw) {
                AppWorkspaceRegistry.shared.handleGraticuleURL(url)
            }
        }
    }

    private var toolbarMenuMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if #unavailable(macOS 15.0) {
            toolbarMenuMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
                LegacyToolbarMenu.handle(event)
            }
        }
        showPendingWorkspace()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            WhatsNewView.showIfNeeded()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let handoffs = urls.filter { $0.scheme == "graticule" }
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty {
            AppWorkspaceRegistry.shared.handleLocalFileURLs(files)
            if application.isRunning { showPendingWorkspace() }
        }
        for url in handoffs {
            AppWorkspaceRegistry.shared.handleGraticuleURL(url)
        }
    }

    private func showPendingWorkspace() {
        DispatchQueue.main.async {
            let registry = AppWorkspaceRegistry.shared
            registry.flushPendingHandoffsIfReady()
            let workspace = registry.primaryLocal
            guard !workspace.pendingLaunchURLs.isEmpty, workspace.sessionOrder.isEmpty else { return }
            registry.openWindowHandler?(workspace.createOrClaimInitialSessionID())
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        true
    }

    @objc func newWindowForTab(_ sender: Any?) {
        guard WorkspaceDestination.preferred == .tab else { return }
        let keyWindow = NSApp.keyWindow
        let active = AppWorkspaceRegistry.shared.activeWorkspace(for: keyWindow)
        active.openWorkspace(.tab, from: keyWindow)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let toolbarMenuMonitor { NSEvent.removeMonitor(toolbarMenuMonitor) }
        AppWorkspaceRegistry.shared.terminateAllImmediately()
    }
}

@main
struct GraticuleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.activeSessionID) private var focusedSessionID

    var body: some Scene {
        // Finder can suppress the default window. Install the app-level action
        // before the first workspace view (and its task) exists.
        let _ = AppWorkspaceRegistry.shared.openWindowHandler = { [openWindow] id in
            openWindow(id: "workspace", value: id)
        }
        WindowGroup(id: "workspace", for: UUID.self) { $sessionID in
            WorkspaceWindowView(sessionID: sessionID)
        } defaultValue: {
            AppWorkspaceRegistry.shared.primaryLocal.createOrClaimInitialSessionID()
        }
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 1240, height: 820)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Graticule") { AboutView.show() }
                Button("What's New…") { WhatsNewView.show(tab: .whatsNew) }
                Divider()
                Button("Install 'graticule' Command…") {
                    let alert = NSAlert()
                    do {
                        let path = try CommandLineInstaller.install()
                        alert.alertStyle = .informational
                        alert.messageText = "Command Line Tool Installed"
                        let hint = path.contains("/.local/bin/")
                            ? "\n\nMake sure ~/.local/bin is in your shell PATH."
                            : ""
                        alert.informativeText = "Installed symlink at:\n\(path)\(hint)"
                    } catch {
                        alert.alertStyle = .warning
                        alert.messageText = "Installation Failed"
                        alert.informativeText = error.localizedDescription
                    }
                    alert.runModal()
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("Open Dataset…") {
                    post(.openDataset)
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Connect to Remote Server…") {
                    AppWorkspaceRegistry.shared.activeWorkspace(for: NSApp.keyWindow).showRemoteConnectSheet = true
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])

                Button("Disconnect Remote Server") {
                    let active = AppWorkspaceRegistry.shared.activeWorkspace(for: NSApp.keyWindow)
                    Task { await active.disconnectRemote() }
                }
                .disabled(AppWorkspaceRegistry.shared.activeWorkspace(for: NSApp.keyWindow).remoteConnection == nil)

                Divider()

                Button("New Window") {
                    AppWorkspaceRegistry.shared.openNewLocalWindow()
                }
                .keyboardShortcut("n", modifiers: .command)

                if WorkspaceDestination.preferred == .tab {
                    Button("New Tab") {
                        let active = AppWorkspaceRegistry.shared.activeWorkspace(for: NSApp.keyWindow)
                        active.openWorkspace(.tab, from: NSApp.keyWindow)
                    }
                    .keyboardShortcut("t", modifiers: .command)
                }

                Divider()

                Button("Quick Export Image…") {
                    post(.quickExportImage)
                }
                .keyboardShortcut("s", modifiers: .command)

                Button("Copy Image") {
                    post(.copyImage)
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])

                Divider()

                Button("Export Publication Image…") {
                    post(.exportImage)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])

                Button("Export GMT Script…") {
                    post(.exportScript)
                }
            }

            CommandMenu("Plot") {
                Button("Pan Mode") {
                    post(.panMode)
                }
                Button("Select Subregion Mode") {
                    post(.selectMode)
                }

                Divider()

                Button("Fit Window") {
                    post(.fitWindow)
                }
                .keyboardShortcut("0", modifiers: .command)

                Button("Actual Size") {
                    post(.actualSize)
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("Refresh Plot") {
                    post(.refresh)
                }
                .keyboardShortcut("r", modifiers: .command)

                Divider()

                Button("Back in Region History") {
                    post(.back)
                }
                .keyboardShortcut("[", modifiers: .command)

                Button("Forward in Region History") {
                    post(.forward)
                }
                .keyboardShortcut("]", modifiers: .command)

                Button("Reset to Full Extent") {
                    post(.fullExtent)
                }
                .keyboardShortcut("0", modifiers: [.command, .shift])

                Divider()

                Button("GMT Script Editor…") {
                    post(.openScriptEditor)
                }
                .keyboardShortcut("e", modifiers: .command)

                Button("Toggle Inspector") {
                    post(.toggleInspector)
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
            }

            CommandGroup(replacing: .help) {
                Button("Graticule Quick Guide…") {
                    WhatsNewView.show(tab: .guide)
                }
            }
        }

        Settings {
            SettingsView(workspace: .shared)
        }
    }

    private func post(_ command: AppCommandKind) {
        let target = AppWorkspaceRegistry.shared.activeSessionID(for: NSApp.keyWindow, focused: focusedSessionID)
        guard let target else {
            if case .openDataset = command {
                AppWorkspaceRegistry.shared.activeWorkspace(for: NSApp.keyWindow).openFileDialog(in: nil)
            }
            return
        }
        command.send(to: target)
    }
}
