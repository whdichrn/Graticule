import AppKit
import SwiftUI

struct ReleaseNoteEntry: Codable, Sendable, Equatable, Identifiable {
    let version: String
    let date: String
    let title: String
    let highlights: [String]

    var id: String { version }
}

struct WhatsNewView: View {
    static let lastSeenVersionKey = "Graticule.lastSeenReleaseVersion"

    private static var activeWindow: NSWindow?

    static func currentVersion() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.9.0"
    }

    static func loadReleases() -> [ReleaseNoteEntry] {
        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("python/graticule/releases.json"))
        }
        if let root = BackendEnvironment.detectSourceRoot() {
            candidates.append(URL(fileURLWithPath: root).appendingPathComponent("graticule/releases.json"))
        }
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let parsed = try? JSONDecoder().decode([ReleaseNoteEntry].self, from: data),
               !parsed.isEmpty {
                return parsed
            }
        }
        return []
    }

    @MainActor
    static func showIfNeeded() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        if CommandLine.arguments.contains("--self-check") { return }
        let version = currentVersion()
        let seen = UserDefaults.standard.string(forKey: lastSeenVersionKey)
        guard seen != version else { return }
        let releases = loadReleases()
        guard let entry = releases.first(where: { $0.version == version }) ?? releases.first else { return }
        UserDefaults.standard.set(version, forKey: lastSeenVersionKey)
        present(entry: entry, markSeenVersion: version)
    }

    @MainActor
    static func show() {
        let releases = loadReleases()
        let version = currentVersion()
        guard let entry = releases.first(where: { $0.version == version }) ?? releases.first else { return }
        UserDefaults.standard.set(version, forKey: lastSeenVersionKey)
        present(entry: entry, markSeenVersion: version)
    }

    @MainActor
    private static func present(entry: ReleaseNoteEntry, markSeenVersion: String) {
        let closeAction: @MainActor () -> Void = {
            UserDefaults.standard.set(markSeenVersion, forKey: lastSeenVersionKey)
            activeWindow?.close()
            activeWindow = nil
        }
        let view = WhatsNewView(entry: entry, onContinue: closeAction)
        if let existing = activeWindow {
            existing.contentViewController = NSHostingController(rootView: view)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
        panel.styleMask = [.titled, .closable, .fullSizeContentView]
        panel.title = "What's New in Graticule"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.tabbingMode = .disallowed
        panel.isReleasedWhenClosed = false
        panel.center()
        activeWindow = panel
        panel.makeKeyAndOrderFront(nil)
    }

    let entry: ReleaseNoteEntry
    let onContinue: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("What's New in Graticule \(entry.version)")
                        .font(.title2.bold())
                    Text(entry.title)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !entry.date.isEmpty {
                        Text("Released \(entry.date)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(entry.highlights.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "sparkle")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                                .padding(.top, 3)
                            Text(attributedHighlight(line))
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)

            HStack {
                Spacer()
                Button("Continue") {
                    onContinue()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 480)
    }

    private func attributedHighlight(_ raw: String) -> AttributedString {
        if let parsed = try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return parsed
        }
        return AttributedString(raw)
    }
}
