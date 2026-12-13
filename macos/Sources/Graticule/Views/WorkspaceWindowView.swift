import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceWindowView: View {
    @Environment(\.openWindow) private var openWindow

    let sessionID: UUID
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var session: PlotSession

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showInspector = true
    @State private var showScriptSheet = false
    @State private var isDropTargeted = false

    init(sessionID: UUID, workspace: WorkspaceManager = .shared) {
        self.sessionID = sessionID
        self.workspace = workspace
        self.session = workspace.session(for: sessionID)
    }

    static let tabbingIdentifier = "GraticuleWorkspace"

    // A new SwiftUI scene is already on screen when its view gets the window.
    // Construct secondary tabs offscreen so AppKit can group them first.
    static func makeTab(for session: PlotSession, in workspace: WorkspaceManager, parent: NSWindow) -> NSWindow {
        let host = NSHostingController(rootView: WorkspaceWindowView(sessionID: session.id, workspace: workspace))
        if #available(macOS 14.0, *) { host.sceneBridgingOptions = .all }
        let window = NSWindow(contentRect: parent.contentRect(forFrameRect: parent.frame),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.tabbingIdentifier = parent.tabbingIdentifier
        window.tabbingMode = .preferred
        window.title = "Graticule"
        session.window = window
        window.contentViewController = host
        if #unavailable(macOS 14.0) {
            // Ventura's hosting controller cannot bridge a SwiftUI toolbar.
            window.toolbar = LegacyWorkspaceToolbar(session: session)
        }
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
        }
        .navigationTitle(windowTitle)
        .navigationSubtitle(windowSubtitle)
        .toolbar(id: "Graticule.Workspace") {
            ToolbarItem(id: "mode", placement: .principal) {
                Picker("Mode", selection: $session.interactionMode) {
                    Image(systemName: "hand.raised")
                        .tag(InteractionMode.pan)
                        .help("Pan Mode (drag to move, Shift-drag to box-select)")
                    Image(systemName: "rectangle.dashed")
                        .tag(InteractionMode.select)
                        .help("Select Mode (drag a box to drill down; hold Option for new tab)")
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
                    Menu("Open in New Tab") {
                        polarButton(.arctic, newTab: true)
                        polarButton(.antarctic, newTab: true)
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
                Button {
                    workspace.exportImage(for: session.id)
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .disabled(session.config == nil)
                .help("Export publication image (⇧⌘E)")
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
        .background(WorkspaceWindowBridge(session: session, title: windowTitle, subtitle: windowSubtitle))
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
            if workspace.openWindowHandler == nil {
                workspace.openWindowHandler = { [openWindow] nextID in
                    openWindow(id: "workspace", value: nextID)
                }
            }
            await workspace.ensureBackendConfigured()
            workspace.flushPendingLaunchURLsIfReady()
        }
    }

    private var windowTitle: String {
        if let varName = session.variableName, let path = session.datasetPath {
            let fileName = URL(fileURLWithPath: path).lastPathComponent
            if session.regionHistory.isDrilledDown, let label = session.regionHistory.current?.label {
                return "\(varName) — \(fileName) · \(label)"
            }
            return "\(varName) — \(fileName)"
        }
        return "Graticule"
    }

    private var windowSubtitle: String {
        if let proj = session.config?.projection {
            return "-J\(proj)"
        }
        return ""
    }

    private func polarButton(_ preset: PolarPreset, newTab: Bool = false) -> some View {
        Button(preset.rawValue) { handle(.polar(preset, newTab: newTab)) }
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
        handle(cmd)
    }

    private func handle(_ cmd: AppCommandKind) {
        switch cmd {
        case .openDataset:
            workspace.openFileDialog(in: sessionID)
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
        case .toggleSidebar:
            columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
        case let .polar(preset, newTab):
            Task {
                await workspace.applySubregion(
                    inSession: sessionID, region: preset.region, label: preset.label,
                    explicitProjection: preset.projection,
                    openInNewTab: newTab || workspace.environment.boxSelectOpensNewTab
                )
            }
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
final class WorkspaceToolbarPreference {
    private let defaults: UserDefaults
    private let key = "workspaceToolbarDisplayMode"
    private var observation: NSKeyValueObservation?
    private var lastMode: NSToolbar.DisplayMode = .default

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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
    @ObservedObject var session: PlotSession
    let title: String
    let subtitle: String

    func makeNSView(context: Context) -> WindowObserver {
        WindowObserver(session: session)
    }

    func updateNSView(_ view: WindowObserver, context: Context) {
        guard let window = view.window, let toolbar = window.toolbar as? LegacyWorkspaceToolbar else { return }
        if window.title != title { window.title = title }
        if window.subtitle != subtitle { window.subtitle = subtitle }
        toolbar.updateItems()
    }

    final class WindowObserver: NSView {
        private let session: PlotSession
        private weak var observedWindow: NSWindow?
        private let toolbarPreference = WorkspaceToolbarPreference()
        private var toolbarObservation: NSKeyValueObservation?

        init(session: PlotSession) {
            self.session = session
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, observedWindow !== window else { return }
            observedWindow = window
            session.window = window
            window.tabbingIdentifier = WorkspaceWindowView.tabbingIdentifier
            window.tabbingMode = .preferred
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

        @objc private func becameKey() {
            if let toolbar = window?.toolbar { toolbarPreference.restore(on: toolbar) }
            let id = session.id
            Task { @MainActor in
                let workspace = WorkspaceManager.shared
                if workspace.sessions[id] != nil { workspace.activeSessionID = id }
            }
        }

        @objc private func willClose() {
            let id = session.id
            Task { @MainActor in WorkspaceManager.shared.unregisterSession(id: id) }
        }
    }
}

@MainActor
enum PolarGraticuleIcon {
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
