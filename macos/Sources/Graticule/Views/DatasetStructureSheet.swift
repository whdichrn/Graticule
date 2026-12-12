import AppKit
import SwiftUI

struct DatasetStructureSheet: View {
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var session: PlotSession
    let datasetPath: String

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var wrapLines = true
    @State private var didCopy = false
    @State private var summary = ""

    private var dataset: DatasetMeta? {
        workspace.dataset(for: datasetPath)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let dataset {
                headerView(for: dataset)
                Divider()
                cdlContent
                    .task(id: dataset.filePath) { summary = dataset.cdlSummary() }
            } else {
                AdaptiveEmptyState(
                    "Dataset Closed",
                    systemImage: "doc.questionmark",
                    description: "The inspected file is no longer loaded."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 680, idealWidth: 760, minHeight: 500, idealHeight: 600)
    }

    @ViewBuilder
    private func headerView(for dataset: DatasetMeta) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text("CDL")
                    .font(.title3.weight(.semibold))
                Text("\(dataset.dimensions.count) dims · \(dataset.variables.count) vars")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()

                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(summary, forType: .string)
                    didCopy = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                } label: {
                    Label(didCopy ? "Copied" : "Copy CDL", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                }
                .controlSize(.small)
                .disabled(summary.isEmpty)

                Button("Done") {
                    session.structureSheetDatasetPath = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)
            }

            Text(dataset.filePath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    TextField("Filter CDL lines…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.subheadline)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))

                Toggle("Wrap lines", isOn: $wrapLines)
                    .toggleStyle(.checkbox)
                    .font(.subheadline)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var cdlContent: some View {
        let raw = summary
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let displayed: String = {
            guard !query.isEmpty else { return raw }
            let matched = raw
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { $0.lowercased().contains(query) }
                .map(String.init)
            return matched.isEmpty ? "// No lines matching \"\(searchText)\"" : matched.joined(separator: "\n")
        }()

        CDLTextView(text: displayed, wrapLines: wrapLines)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct CDLTextView: NSViewRepresentable {
    let text: String
    let wrapLines: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.autohidesScrollers = true
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.usesFindBar = true
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textContainerInset = NSSize(width: 12, height: 12)
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, let container = view.textContainer else { return }
        let textChanged = view.string != text
        let wrapChanged = container.widthTracksTextView != wrapLines || scroll.hasHorizontalScroller == wrapLines
        guard textChanged || wrapChanged else { return }
        if wrapChanged {
            scroll.hasHorizontalScroller = !wrapLines
            view.isHorizontallyResizable = !wrapLines
            view.autoresizingMask = wrapLines ? [.width] : []
            container.widthTracksTextView = wrapLines
            if wrapLines {
                view.setFrameSize(NSSize(width: scroll.contentSize.width, height: view.frame.height))
            } else {
                container.containerSize = view.maxSize
            }
        }
        if textChanged { view.string = text }
        if !wrapLines { view.sizeToFit() }
        if textChanged || wrapLines {
            view.scroll(NSPoint(x: 0, y: textChanged ? 0 : scroll.contentView.bounds.minY))
        }
    }
}
