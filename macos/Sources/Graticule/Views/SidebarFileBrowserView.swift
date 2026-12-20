import AppKit
import SwiftUI

struct FileBrowserBreadcrumbs: View {
    let rootDir: String
    let currentDir: String
    let onSelect: (String) -> Void

    private var segments: [(label: String, path: String)] {
        let normRoot = URL(fileURLWithPath: rootDir).standardizedFileURL.path
        let normCurrent = URL(fileURLWithPath: currentDir).standardizedFileURL.path
        let rootLabel = URL(fileURLWithPath: normRoot).lastPathComponent
        var items: [(String, String)] = [(rootLabel.isEmpty ? "/" : rootLabel, normRoot)]
        guard normCurrent != normRoot else { return items }
        let prefix = normRoot.hasSuffix("/") ? normRoot : "\(normRoot)/"
        guard normCurrent.hasPrefix(prefix) else {
            return [(URL(fileURLWithPath: normCurrent).lastPathComponent, normCurrent)]
        }
        let rel = String(normCurrent.dropFirst(prefix.count))
        var cursor = normRoot
        for part in rel.split(separator: "/") {
            let name = String(part)
            cursor = cursor.hasSuffix("/") ? "\(cursor)\(name)" : "\(cursor)/\(name)"
            items.append((name, cursor))
        }
        return items
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                let items = segments
                ForEach(Array(items.enumerated()), id: \.offset) { idx, seg in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    let isLast = idx == items.count - 1
                    Button {
                        onSelect(seg.path)
                    } label: {
                        Text(seg.label)
                            .font(.caption)
                            .fontWeight(isLast ? .semibold : .regular)
                            .foregroundStyle(isLast ? .primary : .secondary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .disabled(isLast)
                }
            }
        }
    }
}

struct SidebarSectionHeader<Actions: View>: View {
    let title: String
    var count: Int?
    @Binding var isExpanded: Bool
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 4) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let count, count > 0 {
                        Text("\(count)")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 6) {
                actions()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
    }
}

struct SidebarFileBrowserView: View {
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var session: PlotSession
    @Binding var isExpanded: Bool
    let fillsAvailableHeight: Bool

    private static let heightKey = "Graticule.sidebarBrowserHeight"
    private static let minHeight: CGFloat = 90
    private static let maxHeight: CGFloat = 460

    @State private var drawerHeight: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: heightKey)
        if saved >= Double(minHeight) && saved <= Double(maxHeight) {
            return CGFloat(saved)
        }
        return 190
    }()
    @State private var dragStartHeight: CGFloat?

    @State private var currentDir: String = ""
    @State private var parentDir: String?
    @State private var entries: [RemoteFileEntry] = []
    @State private var filterText: String = ""
    @State private var showFilter = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var hoveredID: String?

    private var filteredEntries: [RemoteFileEntry] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter { $0.name.lowercased().contains(q) }
    }

    private var loadedPaths: Set<String> {
        Set(workspace.datasets.map(\.filePath))
    }

    var body: some View {
        VStack(spacing: 0) {
            SidebarSectionHeader(title: "Files", isExpanded: $isExpanded) {
                if workspace.remoteConnection == nil {
                    Button {
                        workspace.chooseLocalRootFolder()
                    } label: {
                        Image(systemName: "folder")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Change folder")
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.12)) {
                        showFilter.toggle()
                        if !showFilter { filterText = "" }
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.caption2)
                        .foregroundStyle(showFilter || !filterText.isEmpty ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help("Filter files")

                Button {
                    Task { await load(dir: currentDir.isEmpty ? workspace.resolvedInitialBrowseDir() : currentDir) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
                .help("Refresh directory")
            }

            if isExpanded {
                VStack(spacing: 4) {
                    HStack(spacing: 6) {
                        Button {
                            if let parentDir {
                                Task { await load(dir: parentDir) }
                            }
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.borderless)
                        .disabled(parentDir == nil || isLoading)
                        .help("Parent folder")

                        if let root = workspace.browseRootDir, !currentDir.isEmpty {
                            FileBrowserBreadcrumbs(rootDir: root, currentDir: currentDir) { target in
                                Task { await load(dir: target) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Spacer()
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 2)

                    if showFilter || !filterText.isEmpty {
                        HStack(spacing: 5) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                                .font(.caption2)
                            TextField("Filter files…", text: $filterText)
                                .textFieldStyle(.plain)
                                .font(.caption)
                            if !filterText.isEmpty {
                                Button {
                                    filterText = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                        .font(.caption2)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                        .padding(.horizontal, 10)
                        .padding(.bottom, 2)
                    }

                    contentList
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(
                    height: fillsAvailableHeight ? nil : drawerHeight,
                    alignment: .top
                )
                .frame(maxHeight: fillsAvailableHeight ? .infinity : drawerHeight)

                if !fillsAvailableHeight {
                    Rectangle()
                        .fill(Color.clear)
                        .frame(height: 5)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering {
                                NSCursor.resizeUpDown.push()
                            } else {
                                NSCursor.pop()
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { value in
                                    let base = dragStartHeight ?? drawerHeight
                                    dragStartHeight = base
                                    let next = min(Self.maxHeight, max(Self.minHeight, base + value.translation.height))
                                    drawerHeight = next
                                }
                                .onEnded { _ in
                                    dragStartHeight = nil
                                    UserDefaults.standard.set(Double(drawerHeight), forKey: Self.heightKey)
                                }
                        )
                }
            }
        }
        .task(id: workspace.browseRootDir) {
            await load(dir: workspace.resolvedInitialBrowseDir())
        }
        .onChange(of: workspace.lastBrowsedDir) { nextDir in
            guard let nextDir, !nextDir.isEmpty, nextDir != currentDir else { return }
            Task { await load(dir: nextDir) }
        }
    }

    @ViewBuilder
    private var contentList: some View {
        if isLoading && entries.isEmpty {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage {
            VStack(spacing: 4) {
                Text(errorMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.center)
                Button("Retry") {
                    Task { await load(dir: currentDir.isEmpty ? workspace.resolvedInitialBrowseDir() : currentDir) }
                }
                .controlSize(.mini)
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredEntries.isEmpty {
            Text(entries.isEmpty ? "No supported files" : "No matches")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filteredEntries) { entry in
                        let isLoaded = !entry.isDir && loadedPaths.contains(entry.path)
                        let isHovered = hoveredID == entry.id
                        Button {
                            if entry.isDir {
                                Task { await load(dir: entry.path) }
                            } else {
                                openFile(entry.path)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: entry.isDir ? "folder.fill" : (isLoaded ? "checkmark.circle.fill" : "doc.text"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(entry.isDir ? Color.accentColor : (isLoaded ? .green : .secondary))
                                    .frame(width: 15)
                                Text(entry.name)
                                    .font(.system(size: 13))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                if !entry.isDir {
                                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                isHovered ? Color.primary.opacity(0.08) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { inside in
                            hoveredID = inside ? entry.id : (hoveredID == entry.id ? nil : hoveredID)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
            }
        }
    }

    private func load(dir: String?) async {
        guard workspace.browseRootDir != nil else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let listing = try await workspace.rpc.listRemoteDirectory(path: dir)
            currentDir = listing.dir
            parentDir = listing.parent
            entries = listing.entries
            workspace.rememberBrowsedDir(listing.dir)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openFile(_ path: String) {
        Task {
            if workspace.remoteConnection != nil {
                await workspace.openRemotePaths([path], preferredSessionID: session.id)
            } else {
                await workspace.openFiles([URL(fileURLWithPath: path)], preferredSessionID: session.id)
            }
        }
    }
}
