import AppKit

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
