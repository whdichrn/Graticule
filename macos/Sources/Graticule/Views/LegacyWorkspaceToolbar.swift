import AppKit

enum PolarPreset: String, Sendable {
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

// On macOS 13 only the first window is a SwiftUI scene. Give AppKit-hosted
// tabs the same commands without opening a second visible window first.
@MainActor
final class LegacyWorkspaceToolbar: NSToolbar, NSToolbarDelegate {
    private let session: PlotSession
    private typealias ID = NSToolbarItem.Identifier
    private static let mode = ID("Mode")
    private static let polar = ID("Polar")
    private static let buttons: [ID: (String, AppCommandKind)] = [
        ID("Sidebar"): ("sidebar.left", .toggleSidebar),
        ID("Fit"): ("arrow.up.left.and.arrow.down.right", .fitWindow),
        ID("1:1"): ("1.magnifyingglass", .actualSize),
        ID("Render"): ("arrow.clockwise", .refresh),
        ID("Script"): ("terminal", .openScriptEditor),
        ID("Export"): ("square.and.arrow.up", .exportImage),
        ID("Inspector"): ("sidebar.right", .toggleInspector)
    ]

    init(session: PlotSession) {
        self.session = session
        super.init(identifier: "GraticuleWorkspaceToolbar")
        delegate = self
        allowsUserCustomization = true
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ID("Sidebar"), .flexibleSpace, Self.mode, Self.polar, ID("Fit"), ID("1:1"), ID("Render"),
         .flexibleSpace, ID("Script"), ID("Export"), ID("Inspector")]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item: NSToolbarItem
        if id == Self.mode {
            let icons = ["hand.raised", "rectangle.dashed"].compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            item = NSToolbarItemGroup(itemIdentifier: id, images: icons, selectionMode: .selectOne,
                                      labels: ["Pan", "Select"], target: self, action: #selector(changeMode))
        } else if id == Self.polar {
            let polar = NSMenuToolbarItem(itemIdentifier: id)
            polar.image = PolarGraticuleIcon.toolbarImage
            polar.menu = polarMenu()
            item = polar
        } else if let (symbol, _) = Self.buttons[id] {
            item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: id.rawValue)
            item.target = self
            item.action = #selector(performCommand)
        } else {
            return nil
        }
        item.label = id.rawValue
        item.paletteLabel = item.label
        item.autovalidates = false
        update(item)
        return item
    }

    func updateItems() {
        for item in items { update(item) }
    }

    private func update(_ item: NSToolbarItem) {
        if let mode = item as? NSToolbarItemGroup, item.itemIdentifier == Self.mode {
            mode.selectedIndex = session.interactionMode == .pan ? 0 : 1
        } else if item.itemIdentifier == Self.polar {
            item.isEnabled = session.config != nil
        } else if let (_, command) = Self.buttons[item.itemIdentifier] {
            switch command {
            case .fitWindow, .actualSize: item.isEnabled = session.currentRender != nil
            case .toggleInspector, .toggleSidebar: item.isEnabled = true
            default: item.isEnabled = session.config != nil
            }
        }
    }

    @objc private func performCommand(_ sender: NSToolbarItem) {
        Self.buttons[sender.itemIdentifier]?.1.send(to: session.id)
    }

    @objc private func changeMode(_ sender: NSToolbarItemGroup) {
        session.interactionMode = sender.selectedIndex == 0 ? .pan : .select
    }

    private func polarMenu() -> NSMenu {
        let menu = NSMenu()
        let newTab = NSMenu()
        func add(_ preset: PolarPreset, to parent: NSMenu) {
            let item = parent.addItem(withTitle: preset.rawValue, action: #selector(choosePolar), keyEquivalent: "")
            item.target = self
            item.representedObject = AppCommandKind.polar(preset, newTab: parent === newTab)
        }
        for preset in [PolarPreset.arctic, .highArctic, .antarctic, .highAntarctic] { add(preset, to: menu) }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open in New Tab", action: nil, keyEquivalent: "").submenu = newTab
        add(.arctic, to: newTab)
        add(.antarctic, to: newTab)
        return menu
    }

    @objc private func choosePolar(_ sender: NSMenuItem) {
        (sender.representedObject as? AppCommandKind)?.send(to: session.id)
    }
}

// Before macOS 15, toolbar customization and the display-mode menu
// cannot be enabled independently. Keep tab and content menus untouched.
@MainActor
final class LegacyToolbarMenu: NSObject {
    static func handle(_ event: NSEvent) -> NSEvent? {
        guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
              let window = event.window, window.tabbingIdentifier == WorkspaceWindowView.tabbingIdentifier,
              let toolbar = window.toolbar, toolbar.isVisible,
              let content = window.contentView,
              isToolbarPoint(event.locationInWindow, in: window) else { return event }
        let menu = LegacyToolbarMenu(toolbar: toolbar)
        withExtendedLifetime(menu) {
            NSMenu.popUpContextMenu(menu.menu, with: event, for: content)
        }
        return nil
    }

    static func isToolbarPoint(_ point: NSPoint, in window: NSWindow) -> Bool {
        guard point.y >= window.contentLayoutRect.maxY else { return false }
        for accessory in window.titlebarAccessoryViewControllers {
            let view = accessory.view
            if view.convert(view.bounds, to: nil).contains(point) { return false }
        }
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(kind),
               button.convert(button.bounds, to: nil).contains(point) { return false }
        }
        return true
    }

    let menu = NSMenu()
    private let toolbar: NSToolbar

    init(toolbar: NSToolbar) {
        self.toolbar = toolbar
        super.init()
        for (title, mode) in [("Icon and Text", NSToolbar.DisplayMode.iconAndLabel), ("Icon Only", .iconOnly)] {
            let item = menu.addItem(withTitle: title, action: #selector(selectMode), keyEquivalent: "")
            item.target = self
            item.tag = Int(mode.rawValue)
            item.state = toolbar.displayMode == mode ? .on : .off
        }
        if toolbar.allowsUserCustomization {
            menu.addItem(.separator())
            menu.addItem(withTitle: "Customize Toolbar…", action: #selector(NSToolbar.runCustomizationPalette(_:)),
                         keyEquivalent: "").target = toolbar
        }
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        if let mode = NSToolbar.DisplayMode(rawValue: UInt(sender.tag)) {
            toolbar.displayMode = mode
        }
    }
}
