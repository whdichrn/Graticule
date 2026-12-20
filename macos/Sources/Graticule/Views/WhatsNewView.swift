import AppKit
import SwiftUI

struct ReleaseNoteEntry: Codable, Sendable, Equatable, Identifiable {
    let version: String
    let date: String
    let title: String
    let highlights: [String]

    var id: String { version }
}

struct GuideSection: Codable, Sendable, Equatable, Identifiable {
    let heading: String
    let items: [String]

    var id: String { heading }
}

struct ReleaseBundle: Codable, Sendable, Equatable {
    let releases: [ReleaseNoteEntry]
    let guide: [GuideSection]

    init(releases: [ReleaseNoteEntry] = [], guide: [GuideSection] = []) {
        self.releases = releases
        self.guide = guide
    }

    static func decode(from data: Data) throws -> ReleaseBundle {
        let decoder = JSONDecoder()
        if let bundle = try? decoder.decode(ReleaseBundle.self, from: data) {
            return bundle
        }
        let legacy = try decoder.decode([ReleaseNoteEntry].self, from: data)
        return ReleaseBundle(releases: legacy, guide: [])
    }
}

struct WhatsNewView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case whatsNew = "What's New"
        case guide = "Quick Guide"

        var id: String { rawValue }
    }

    static let lastSeenVersionKey = "Graticule.lastSeenReleaseVersion"

    private static var activeWindow: NSWindow?

    static func currentVersion() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.9.0"
    }

    static func loadBundle() -> ReleaseBundle {
        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("python/graticule/releases.json"))
        }
        if let root = BackendEnvironment.detectSourceRoot() {
            candidates.append(URL(fileURLWithPath: root).appendingPathComponent("graticule/releases.json"))
        }
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let parsed = try? ReleaseBundle.decode(from: data),
               (!parsed.releases.isEmpty || !parsed.guide.isEmpty) {
                return parsed
            }
        }
        return ReleaseBundle()
    }

    static func loadReleases() -> [ReleaseNoteEntry] {
        loadBundle().releases
    }

    @MainActor
    static func showIfNeeded() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        if CommandLine.arguments.contains("--self-check") { return }
        let version = currentVersion()
        let seen = UserDefaults.standard.string(forKey: lastSeenVersionKey)
        guard seen != version else { return }
        let bundle = loadBundle()
        guard let entry = bundle.releases.first(where: { $0.version == version }) ?? bundle.releases.first else { return }
        UserDefaults.standard.set(version, forKey: lastSeenVersionKey)
        present(entry: entry, guide: bundle.guide, initialTab: .whatsNew, markSeenVersion: version)
    }

    @MainActor
    static func show(tab: Tab = .whatsNew) {
        let bundle = loadBundle()
        let version = currentVersion()
        let entry = bundle.releases.first(where: { $0.version == version }) ?? bundle.releases.first
        guard entry != nil || !bundle.guide.isEmpty else { return }
        UserDefaults.standard.set(version, forKey: lastSeenVersionKey)
        let resolvedTab: Tab = (tab == .guide && !bundle.guide.isEmpty) ? .guide : (entry != nil ? .whatsNew : .guide)
        present(entry: entry, guide: bundle.guide, initialTab: resolvedTab, markSeenVersion: version)
    }

    @MainActor
    private static func present(
        entry: ReleaseNoteEntry?,
        guide: [GuideSection],
        initialTab: Tab,
        markSeenVersion: String
    ) {
        let closeAction: @MainActor () -> Void = {
            UserDefaults.standard.set(markSeenVersion, forKey: lastSeenVersionKey)
            activeWindow?.close()
            activeWindow = nil
        }
        let view = WhatsNewView(
            entry: entry,
            guide: guide,
            initialTab: initialTab,
            onContinue: closeAction
        )
        let newTitle = initialTab == .guide ? "Graticule Quick Guide" : "What's New in Graticule"
        if let existing = activeWindow {
            existing.title = newTitle
            existing.contentViewController = NSHostingController(rootView: view)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
        panel.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        panel.title = newTitle
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.tabbingMode = .disallowed
        panel.isReleasedWhenClosed = false
        panel.contentMinSize = NSSize(width: 480, height: 420)
        panel.setContentSize(NSSize(width: 560, height: 580))
        panel.center()
        activeWindow = panel
        panel.makeKeyAndOrderFront(nil)
    }

    let entry: ReleaseNoteEntry?
    let guide: [GuideSection]
    let onContinue: @MainActor () -> Void
    @State private var selectedTab: Tab

    init(
        entry: ReleaseNoteEntry?,
        guide: [GuideSection] = [],
        initialTab: Tab = .whatsNew,
        onContinue: @escaping @MainActor () -> Void
    ) {
        self.entry = entry
        self.guide = guide
        self.onContinue = onContinue
        _selectedTab = State(initialValue: initialTab)
    }

    private var headerTitle: String {
        if selectedTab == .guide {
            return "Graticule Quick Guide"
        }
        let ver = entry?.version ?? Self.currentVersion()
        return "What's New in Graticule \(ver)"
    }

    private var headerSubtitle: String {
        if selectedTab == .guide {
            return "Quick start for CLI, SSH, and map shortcuts"
        }
        return entry?.title ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(headerTitle)
                        .font(.title2.bold())
                    if !headerSubtitle.isEmpty {
                        Text(headerSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if selectedTab == .whatsNew, let date = entry?.date, !date.isEmpty {
                        Text("Released \(date)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if entry != nil && !guide.isEmpty {
                Picker("", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Divider()

            ScrollView {
                Group {
                    if selectedTab == .guide {
                        guideContent
                    } else if let entry {
                        highlightsContent(entry)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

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
        .frame(minWidth: 480, idealWidth: 560, maxWidth: .infinity, minHeight: 420, idealHeight: 580, maxHeight: .infinity)
    }

    @ViewBuilder
    private func highlightsContent(_ entry: ReleaseNoteEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(entry.highlights.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "sparkle")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .padding(.top, 3)
                    Text(attributedInlineMarkdown(line))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder
    private var guideContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(guide) { section in
                VStack(alignment: .leading, spacing: 6) {
                    Text(section.heading)
                        .font(.headline)
                    ForEach(Array(section.items.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .top, spacing: 8) {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 5, height: 5)
                                .padding(.top, 6)
                            Text(attributedInlineMarkdown(item))
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func attributedInlineMarkdown(_ raw: String) -> AttributedString {
        if let parsed = try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return parsed
        }
        return AttributedString(raw)
    }
}
