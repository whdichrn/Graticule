import AppKit
import SwiftUI

struct AboutView: View {
    private static let window: NSWindow = {
        let panel = NSWindow(contentViewController: NSHostingController(rootView: AboutView()))
        panel.styleMask = [.titled, .closable, .fullSizeContentView]
        panel.title = "About Graticule"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.tabbingMode = .disallowed
        panel.isReleasedWhenClosed = false
        panel.center()
        return panel
    }()

    static func show() {
        window.makeKeyAndOrderFront(nil)
    }

    private let repository = URL(string: "https://github.com/whdichrn/Graticule")!

    private var version: String {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String else { return "Development build" }
        guard let build = info?["CFBundleVersion"] as? String else { return "Version \(version)" }
        return "Version \(version) (\(build))"
    }

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 4) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 88, height: 88)
                    .accessibilityHidden(true)
                Text("Graticule")
                    .font(.title.bold())
                Text(version)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Text("Explore grids and satellite tracks on macOS.\nCreate maps with Generic Mapping Tools (GMT).")
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 20) {
                Link("GitHub", destination: repository)
                Link("Report an Issue", destination: repository.appendingPathComponent("issues"))
                if let license = Bundle.main.url(forResource: "License", withExtension: "txt") {
                    Button("MIT License") { NSWorkspace.shared.open(license) }
                        .buttonStyle(.link)
                }
            }

            Divider()

            VStack(spacing: 6) {
                Text("Inspired by NASA GISS Panoply. Graticule is an independent project with no affiliation to NASA or the GMT team.")
                    .fixedSize(horizontal: false, vertical: true)
                if let copyright = Bundle.main.infoDictionary?["NSHumanReadableCopyright"] as? String {
                    Text(copyright)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(width: 390)
        .fixedSize(horizontal: false, vertical: true)
    }
}
