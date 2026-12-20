import SwiftUI

struct RemoteFileBrowserSheet: View {
    @ObservedObject var workspace: WorkspaceManager
    let targetSessionID: UUID?
    @Environment(\.dismiss) private var dismiss

    @State private var currentDir: String = ""
    @State private var parentDir: String?
    @State private var entries: [RemoteFileEntry] = []
    @State private var selectedPaths: Set<String> = []
    @State private var filterText: String = ""
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var filteredEntries: [RemoteFileEntry] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Remote Files")
                    .font(.title3.weight(.semibold))
                if let label = workspace.remoteConnection?.label {
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            HStack(spacing: 8) {
                Button {
                    if let parentDir {
                        Task { await load(dir: parentDir) }
                    }
                } label: {
                    Image(systemName: "chevron.up")
                }
                .disabled(parentDir == nil || isLoading)
                .help("Go to parent folder")

                if let root = workspace.browseRootDir, !currentDir.isEmpty {
                    FileBrowserBreadcrumbs(rootDir: root, currentDir: currentDir) { target in
                        Task { await load(dir: target) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(currentDir.isEmpty ? (workspace.remoteConnection?.rootDir ?? "/") : currentDir)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("Filter files…", text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.caption)
                    if !filterText.isEmpty {
                        Button {
                            filterText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .frame(width: 150)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))

                Button {
                    Task { await load(dir: currentDir.isEmpty ? workspace.resolvedInitialBrowseDir() : currentDir) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isLoading)
                .help("Refresh directory")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)

            Divider()

            if isLoading && entries.isEmpty {
                ProgressView("Loading remote directory…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    Button("Retry") { Task { await load(dir: currentDir.isEmpty ? nil : currentDir) } }
                        .controlSize(.small)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredEntries.isEmpty {
                Text(entries.isEmpty ? "No supported datasets in this folder." : "No matching files.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredEntries, selection: $selectedPaths) { entry in
                    HStack(spacing: 8) {
                        Image(systemName: entry.isDir ? "folder.fill" : "doc.text")
                            .foregroundStyle(entry.isDir ? Color.accentColor : .secondary)
                        Text(entry.name)
                            .lineLimit(1)
                        Spacer()
                        if !entry.isDir {
                            Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tag(entry.path)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        if entry.isDir {
                            Task { await load(dir: entry.path) }
                        } else {
                            open(paths: [entry.path])
                        }
                    }
                }
                .listStyle(.inset)
            }

            Divider()

            HStack {
                let fileCount = selectedFilePaths.count
                Text(fileCount > 0 ? "\(fileCount) file\(fileCount == 1 ? "" : "s") selected" : "Double-click a folder or dataset")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open Selected") {
                    open(paths: selectedFilePaths)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedFilePaths.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 400, idealHeight: 460)
        .task {
            await load(dir: workspace.resolvedInitialBrowseDir())
        }
    }

    private var selectedFilePaths: [String] {
        entries
            .filter { !$0.isDir && selectedPaths.contains($0.path) }
            .map(\.path)
    }

    private func load(dir: String?) async {
        isLoading = true
        errorMessage = nil
        selectedPaths.removeAll()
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

    private func open(paths: [String]) {
        guard !paths.isEmpty else { return }
        dismiss()
        Task {
            await workspace.openRemotePaths(paths, preferredSessionID: targetSessionID)
        }
    }
}
