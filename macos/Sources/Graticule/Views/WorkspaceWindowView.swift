import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceWindowView: View {
    let sessionID: UUID
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var session: PlotSession
    @StateObject private var toolbarPreference = WorkspaceToolbarPreference()

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showInspector = true
    @State private var showScriptSheet = false
    @State private var isDropTargeted = false

    init(sessionID: UUID, workspace: WorkspaceManager? = nil) {
        let owner = workspace ?? AppWorkspaceRegistry.shared.workspace(forSession: sessionID)
        self.sessionID = sessionID
        self.workspace = owner
        self.session = owner.session(for: sessionID)
    }

    static var separateTitleRow: Bool {
        if #available(macOS 26.0, *) { return false }
        return true
    }

    private var inspectorHostsActions: Bool {
        // Ventura's inspector is an ordinary view in the main content column.
        if #available(macOS 14.0, *) { return showInspector }
        return false
    }

    // A new SwiftUI scene is already on screen when its view gets the window.
    // Construct secondary tabs offscreen so AppKit can group them first.
    @available(macOS 14.0, *)
    static func makeTab(for session: PlotSession, in workspace: WorkspaceManager, parent: NSWindow) -> NSWindow {
        let host = NSHostingController(rootView: WorkspaceWindowView(sessionID: session.id, workspace: workspace))
        host.sceneBridgingOptions = .all
        let window = NSWindow(contentRect: parent.contentRect(forFrameRect: parent.frame),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.tabbingIdentifier = workspace.tabbingIdentifier
        window.tabbingMode = .preferred
        window.title = "Graticule"
        session.window = window
        window.contentViewController = host
        window.setFrame(parent.frame, display: false)
        return window
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            DatasetSidebarView(workspace: workspace, session: session)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 380)
        } detail: {
            PlotCanvasContainerView(workspace: workspace, session: session)
        }
        .adaptiveInspector(isPresented: $showInspector) {
            PlotInspectorView(workspace: workspace, session: session)
                .toolbar(id: toolbarPreference.identifier + ".Inspector") {
                    if inspectorHostsActions { trailingActions }
                }
        }
        .navigationTitle(displayTitle)
        .navigationSubtitle(Self.separateTitleRow ? "" : windowSubtitle)
        .toolbar(id: toolbarPreference.identifier) {
            ToolbarItem(id: "mode", placement: .principal) {
                Picker("Mode", selection: $session.interactionMode) {
                    Image(systemName: "hand.raised")
                        .tag(InteractionMode.pan)
                        .help("Pan Mode (drag to move, Shift-drag to box-select, hold Option for exact bounds)")
                    Image(systemName: "rectangle.dashed")
                        .tag(InteractionMode.select)
                        .help("Select a region (snaps outward). Hold Option for exact bounds, Command to open in a new \(WorkspaceDestination.preferred.noun).")
                }
                .pickerStyle(.segmented)
                .frame(width: 78)
            }

            ToolbarItem(id: "polar", placement: .principal) {
                Menu {
                    Section("Arctic (North Pole)") {
                        polarButton(.arctic)
                        polarButton(.highArctic)
                    }
                    Section("Antarctic (South Pole)") {
                        polarButton(.antarctic)
                        polarButton(.highAntarctic)
                    }
                    Divider()
                    Menu(WorkspaceDestination.preferred.openTitle) {
                        polarButton(.arctic, newWorkspace: true)
                        polarButton(.antarctic, newWorkspace: true)
                    }
                } label: {
                    Label {
                        Text("Polar")
                    } icon: {
                        Image(nsImage: PolarGraticuleIcon.toolbarImage)
                            .renderingMode(.template)
                    }
                }
                .disabled(session.config == nil)
                .help("Polar stereographic presets")
            }

            ToolbarItem(id: "fit", placement: .principal) {
                Button {
                    session.fitRequestToken += 1
                } label: {
                    Label("Fit", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .disabled(session.currentRender == nil)
                .help("Fit map to window (⌘0)")
            }

            ToolbarItem(id: "actualSize", placement: .principal) {
                Button {
                    session.actualSizeRequestToken += 1
                } label: {
                    Label("1:1", systemImage: "1.magnifyingglass")
                }
                .disabled(session.currentRender == nil)
                .help("Actual size 100% (⌘1)")
            }

            ToolbarItem(id: "render", placement: .principal) {
                Button {
                    Task { await session.renderNow() }
                } label: {
                    Label("Render", systemImage: "arrow.clockwise")
                }
                .disabled(session.config == nil)
                .help("Re-render active plot (⌘R)")
            }

            if !inspectorHostsActions { trailingActions }
        }
        .background(WorkspaceWindowBridge(workspace: workspace, session: session, toolbarPreference: toolbarPreference))
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .background(Color.accentColor.opacity(0.06))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showScriptSheet) {
            ScriptEditorSheet(workspace: workspace, session: session)
        }
        .sheet(isPresented: $workspace.showRemoteConnectSheet) {
            RemoteConnectionSheet(workspace: workspace)
        }
        .sheet(isPresented: $workspace.showRemoteFileBrowser) {
            RemoteFileBrowserSheet(workspace: workspace, targetSessionID: sessionID)
        }
        .sheet(isPresented: Binding(
            get: { session.structureSheetDatasetPath != nil },
            set: { presented in
                if !presented {
                    session.structureSheetDatasetPath = nil
                }
            }
        )) {
            if let path = session.structureSheetDatasetPath {
                DatasetStructureSheet(workspace: workspace, session: session, datasetPath: path)
            }
        }
        .focusedSceneValue(\.activeSessionID, sessionID)
        .onReceive(NotificationCenter.default.publisher(for: .graticuleCommand)) { note in
            handleCommandNotification(note)
        }
        .task {
            await workspace.ensureBackendConfigured()
            workspace.flushPendingLaunchURLsIfReady()
        }
    }

    // Keep actions at the window edge even when the inspector owns its own toolbar column.
    @ToolbarContentBuilder
    private var trailingActions: some CustomizableToolbarContent {
        ToolbarItem(id: "actionSpace", placement: .primaryAction) { Spacer() }
        ToolbarItem(id: "script", placement: .primaryAction) {
            Button {
                showScriptSheet = true
            } label: {
                Label("Script", systemImage: "terminal")
            }
            .disabled(session.config == nil)
            .help("Inspect or edit GMT script (⌘E)")
        }

        ToolbarItem(id: "export", placement: .primaryAction) {
            Menu {
                Button("Quick Export Image…") {
                    workspace.quickExportImage(for: session.id)
                }
                .disabled(session.currentRender == nil)

                Button("Copy Image") {
                    workspace.copyCurrentImage(for: session.id)
                }
                .disabled(session.currentRender == nil)

                Divider()

                Button("Export Publication Image…") {
                    workspace.exportImage(for: session.id)
                }

                Button("Export GMT Script…") {
                    workspace.exportScript(for: session.id)
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .disabled(session.config == nil)
            .help("Quick export current image (⌘S) or export publication figure (⇧⌘E)")
        }

        ToolbarItem(id: "inspector", placement: .primaryAction) {
            Button {
                showInspector.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.right")
            }
            .help("Toggle Inspector (⌥⌘I)")
        }
    }

    // Expanded toolbars show only the title, so include the projection there.
    private var displayTitle: String {
        guard Self.separateTitleRow, !windowSubtitle.isEmpty else { return windowTitle }
        return "\(windowTitle) · \(windowSubtitle)"
    }

    private var windowTitle: String {
        if let varName = session.variableName, let path = session.datasetPath {
            let fileName = URL(fileURLWithPath: path).lastPathComponent
            if session.regionHistory.isDrilledDown, let label = session.regionHistory.current?.label {
                return "\(varName) — \(fileName) · \(label)"
            }
            return "\(varName) — \(fileName)"
        }
        if let remote = workspace.remoteConnection {
            let rootName = remote.shortRootName
            return rootName.isEmpty ? remote.shortHost : "\(remote.shortHost) · \(rootName)"
        }
        if let dir = workspace.localRootDir, !dir.isEmpty {
            return URL(fileURLWithPath: dir).lastPathComponent
        }
        return "Graticule"
    }

    private var windowSubtitle: String {
        let proj = session.config.map { "-J\($0.projection)" }
        if let remote = workspace.remoteConnection {
            if let proj {
                return "\(proj) · \(remote.shortHost)"
            }
            return remote.shortHost
        }
        return proj ?? ""
    }

    private func polarButton(_ preset: PolarPreset, newWorkspace: Bool = false) -> some View {
        Button(preset.rawValue) {
            Task {
                await workspace.applySubregion(
                    inSession: sessionID, region: preset.region, label: preset.label,
                    explicitProjection: preset.projection,
                    openInNewWorkspace: newWorkspace || workspace.environment.boxSelectOpensNewWorkspace
                )
            }
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url = item as? URL ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                guard let url, url.isFileURL else { return }
                Task { @MainActor in
                    await workspace.openFiles([url], preferredSessionID: session.id, isDrop: true)
                }
            }
        }
        return accepted
    }

    private func handleCommandNotification(_ note: Notification) {
        guard let targetID = note.userInfo?["sessionID"] as? UUID, targetID == sessionID,
              let cmd = note.userInfo?["command"] as? AppCommandKind else {
            return
        }
        switch cmd {
        case .openDataset:
            workspace.openFileDialog(in: sessionID)
        case .quickExportImage:
            workspace.quickExportImage(for: sessionID)
        case .copyImage:
            workspace.copyCurrentImage(for: sessionID)
        case .exportImage:
            workspace.exportImage(for: sessionID)
        case .exportScript:
            workspace.exportScript(for: sessionID)
        case .openScriptEditor:
            if session.config != nil { showScriptSheet = true }
        case .fitWindow:
            session.fitRequestToken += 1
        case .actualSize:
            session.actualSizeRequestToken += 1
        case .refresh:
            Task { await session.renderNow() }
        case .back:
            Task { await session.navigateBack() }
        case .forward:
            Task { await session.navigateForward() }
        case .fullExtent:
            Task { await session.resetRegionToFullExtent() }
        case .toggleInspector:
            showInspector.toggle()
        case .panMode:
            session.interactionMode = .pan
        case .selectMode:
            session.interactionMode = .select
        }
    }
}

// Share the display mode between SwiftUI windows and AppKit-hosted tabs.
@MainActor
final class WorkspaceToolbarPreference: ObservableObject {
    // AppKit mirrors insertions across toolbars with the same ID, even while a
    // tab is being built. Reuse names only after their previous owners are gone
    // so SwiftUI doesn't save a new toolbar configuration for every tab ever opened.
    private static let owners = NSMapTable<NSNumber, WorkspaceToolbarPreference>.strongToWeakObjects()
    let identifier: String
    private let defaults: UserDefaults
    private let key = "workspaceToolbarDisplayMode"
    private var observation: NSKeyValueObservation?
    private var lastMode: NSToolbar.DisplayMode = .default

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var slot = 0
        while Self.owners.object(forKey: NSNumber(value: slot)) != nil { slot += 1 }
        identifier = "Graticule.Workspace.\(slot)"
        Self.owners.setObject(self, forKey: NSNumber(value: slot))
    }

    func attach(to toolbar: NSToolbar) {
        observation = nil
        if #available(macOS 15.0, *) {
            toolbar.allowsDisplayModeCustomization = true
        }
        restore(on: toolbar)
        observation = toolbar.observe(\.displayMode) { [weak self] toolbar, _ in
            MainActor.assumeIsolated {
                // AppKit also sends unchanged values when dismantling a tab group.
                let mode = toolbar.displayMode
                guard let self, mode != .default, mode != self.lastMode else { return }
                self.lastMode = mode
                self.defaults.set(mode.rawValue, forKey: self.key)
            }
        }
    }

    func restore(on toolbar: NSToolbar) {
        let saved = defaults.object(forKey: key) as? UInt
        let mode = saved.flatMap(NSToolbar.DisplayMode.init(rawValue:)) ?? .iconAndLabel
        lastMode = mode
        if toolbar.displayMode != mode { toolbar.displayMode = mode }
    }
}

private struct WorkspaceWindowBridge: NSViewRepresentable {
    let workspace: WorkspaceManager
    let session: PlotSession
    let toolbarPreference: WorkspaceToolbarPreference

    func makeNSView(context: Context) -> WindowObserver {
        WindowObserver(workspace: workspace, session: session, toolbarPreference: toolbarPreference)
    }

    func updateNSView(_ view: WindowObserver, context: Context) {}

    final class WindowObserver: NSView, NSWindowDelegate {
        private let workspace: WorkspaceManager
        private let session: PlotSession
        private weak var observedWindow: NSWindow?
        nonisolated(unsafe) private weak var originalDelegate: NSWindowDelegate?
        private let toolbarPreference: WorkspaceToolbarPreference
        private var toolbarObservation: NSKeyValueObservation?
        private var isBypassingClosePrompt = false

        init(workspace: WorkspaceManager, session: PlotSession, toolbarPreference: WorkspaceToolbarPreference) {
            self.workspace = workspace
            self.session = session
            self.toolbarPreference = toolbarPreference
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, observedWindow !== window else { return }
            observedWindow = window
            if WorkspaceWindowView.separateTitleRow {
                // Keep the document title on its own row above the controls.
                window.toolbarStyle = .expanded
            }
            session.window = window
            if window.delegate !== self {
                originalDelegate = window.delegate
                window.delegate = self
            }
            // Option B: strictly scope native tab groups to the owning backend workspace.
            window.tabbingIdentifier = workspace.tabbingIdentifier
            window.tabbingMode = WorkspaceDestination.preferred == .tab ? .preferred : .disallowed
            toolbarObservation = window.observe(\.toolbar, options: [.initial]) { [weak self] window, _ in
                MainActor.assumeIsolated {
                    if let toolbar = window.toolbar { self?.toolbarPreference.attach(to: toolbar) }
                }
            }

            let center = NotificationCenter.default
            center.removeObserver(self)
            center.addObserver(self, selector: #selector(becameKey), name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(willClose), name: NSWindow.willCloseNotification, object: window)
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if isBypassingClosePrompt {
                return originalDelegate?.windowShouldClose?(sender) ?? true
            }
            guard workspace.needsCloseConfirmation else {
                return originalDelegate?.windowShouldClose?(sender) ?? true
            }
            let behavior = workspace.environment.remoteCloseBehavior
            switch behavior {
            case .stopBackend:
                workspace.pendingCloseDecision = .stopBackend
                return originalDelegate?.windowShouldClose?(sender) ?? true
            case .keepBackend:
                workspace.pendingCloseDecision = .keepBackend
                return originalDelegate?.windowShouldClose?(sender) ?? true
            case .ask:
                let alert = NSAlert()
                alert.alertStyle = .informational
                let targetLabel = workspace.remoteConnection?.label ?? "Local CLI Server"
                alert.messageText = "Close Backend Server?"
                alert.informativeText = "This is the last window connected to \(targetLabel). Do you want to stop the backend server or keep it running?"
                alert.addButton(withTitle: "Stop Backend & Close")
                alert.addButton(withTitle: "Keep Backend Running")
                alert.addButton(withTitle: "Cancel")
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = "Remember my choice"
                let response = alert.runModal()
                if response == .alertThirdButtonReturn {
                    return false
                }
                let decision: RemoteCloseBehavior = (response == .alertFirstButtonReturn) ? .stopBackend : .keepBackend
                if alert.suppressionButton?.state == .on {
                    workspace.environment.remoteCloseBehavior = decision
                }
                workspace.pendingCloseDecision = decision
                isBypassingClosePrompt = true
                return originalDelegate?.windowShouldClose?(sender) ?? true
            }
        }

        override func responds(to aSelector: Selector!) -> Bool {
            super.responds(to: aSelector) || (originalDelegate?.responds(to: aSelector) ?? false)
        }

        override func forwardingTarget(for aSelector: Selector!) -> Any? {
            if let originalDelegate, originalDelegate.responds(to: aSelector) {
                return originalDelegate
            }
            return super.forwardingTarget(for: aSelector)
        }

        @objc private func becameKey() {
            if let toolbar = window?.toolbar { toolbarPreference.restore(on: toolbar) }
            let id = session.id
            let owner = workspace
            Task { @MainActor in
                if owner.sessions[id] != nil { owner.activeSessionID = id }
            }
        }

        @objc private func willClose() {
            let id = session.id
            let owner = workspace
            Task { @MainActor in owner.unregisterSession(id: id) }
        }
    }
}

private enum PolarPreset: String, Sendable {
    case arctic = "Arctic Ocean (60°N–90°N)"
    case highArctic = "High Arctic (75°N–90°N)"
    case antarctic = "Antarctic Ocean (60°S–90°S)"
    case highAntarctic = "High Antarctic (75°S–90°S)"

    var region: [Double] {
        switch self {
        case .arctic: [0, 360, 60, 90]
        case .highArctic: [0, 360, 75, 90]
        case .antarctic: [0, 360, -90, -60]
        case .highAntarctic: [0, 360, -90, -75]
        }
    }

    var projection: String { region[2] < 0 ? "S0/-90/15c" : "S0/90/15c" }

    var label: String {
        switch self {
        case .arctic: "Arctic 60N–90N"
        case .highArctic: "High Arctic 75N–90N"
        case .antarctic: "Antarctic 60S–90S"
        case .highAntarctic: "High Antarctic 75S–90S"
        }
    }
}

@MainActor
private enum PolarGraticuleIcon {
    static let toolbarImage: NSImage = {
        let size = NSSize(width: 16, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let outerR: CGFloat = 6.2
            let innerR: CGFloat = 3.1

            NSColor.labelColor.setStroke()
            NSColor.labelColor.setFill()

            let outerCircle = NSBezierPath(
                ovalIn: CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2)
            )
            outerCircle.lineWidth = 1.25
            outerCircle.stroke()

            let innerCircle = NSBezierPath(
                ovalIn: CGRect(x: center.x - innerR, y: center.y - innerR, width: innerR * 2, height: innerR * 2)
            )
            innerCircle.lineWidth = 0.9
            innerCircle.stroke()

            let meridians = NSBezierPath()
            meridians.lineWidth = 0.9
            meridians.move(to: CGPoint(x: center.x - outerR, y: center.y))
            meridians.line(to: CGPoint(x: center.x + outerR, y: center.y))
            meridians.move(to: CGPoint(x: center.x, y: center.y - outerR))
            meridians.line(to: CGPoint(x: center.x, y: center.y + outerR))
            meridians.stroke()

            let diag = NSBezierPath()
            diag.lineWidth = 0.75
            let invSqrt2: CGFloat = 1.0 / sqrt(2.0)
            for sx in [-1.0, 1.0] as [CGFloat] {
                for sy in [-1.0, 1.0] as [CGFloat] {
                    diag.move(to: CGPoint(x: center.x + sx * innerR * invSqrt2, y: center.y + sy * innerR * invSqrt2))
                    diag.line(to: CGPoint(x: center.x + sx * outerR * invSqrt2, y: center.y + sy * outerR * invSqrt2))
                }
            }
            diag.stroke()

            let poleDot = NSBezierPath(
                ovalIn: CGRect(x: center.x - 1.05, y: center.y - 1.05, width: 2.1, height: 2.1)
            )
            poleDot.fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
