import AppKit
import SwiftUI

struct DatasetSidebarView: View {
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var session: PlotSession

    @State private var searchText = ""
    @State private var isFilesExpanded = true
    @State private var isDatasetsExpanded = true
    @State private var showVarFilter = false

    var body: some View {
        VStack(spacing: 0) {
            if workspace.browseRootDir != nil {
                SidebarFileBrowserView(
                    workspace: workspace,
                    session: session,
                    isExpanded: $isFilesExpanded,
                    fillsAvailableHeight: !isDatasetsExpanded
                )
                Divider()
            }

            SidebarSectionHeader(
                title: "Datasets",
                count: workspace.datasets.isEmpty ? nil : workspace.datasets.count,
                isExpanded: $isDatasetsExpanded
            ) {
                if !workspace.datasets.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.12)) {
                            showVarFilter.toggle()
                            if !showVarFilter { searchText = "" }
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.caption2)
                            .foregroundStyle(showVarFilter || !searchText.isEmpty ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Filter variables")
                }
            }

            if isDatasetsExpanded {
                if !workspace.datasets.isEmpty && (showVarFilter || !searchText.isEmpty) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                            .font(.caption2)
                        TextField("Filter variables…", text: $searchText)
                            .textFieldStyle(.plain)
                            .font(.caption)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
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
                    .padding(.bottom, 4)
                }

                if workspace.datasets.isEmpty {
                    AdaptiveEmptyState(
                        "No Datasets",
                        systemImage: "doc.badge.plus",
                        description: "Open or drop .nc / .grd / .npz files to explore."
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    NativeDatasetOutlineView(
                        workspace: workspace,
                        session: session,
                        datasets: workspace.datasets,
                        searchText: searchText,
                        inspectedTarget: session.inspectedTarget,
                        plottedDatasetPath: session.datasetPath,
                        plottedVariableName: session.variableName
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                Spacer(minLength: 0)
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    workspace.openFileDialog(in: session.id)
                } label: {
                    Label("Open…", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .font(.subheadline)
                .lineLimit(1)
                Spacer()
                if let remote = workspace.remoteConnection {
                    Button {
                        workspace.showRemoteConnectSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text(remote.shortHost)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Connected to \(remote.label)")
                } else if !workspace.datasets.isEmpty {
                    Text("\(workspace.datasets.count) file\(workspace.datasets.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .onChange(of: workspace.revealFilesBrowserToken) { _ in
            isFilesExpanded = true
        }
    }
}

private final class OutlineNode: NSObject {
    enum Kind {
        case dataset(DatasetMeta)
        case group(datasetPath: String, isPlotableGroup: Bool, groupPath: String, title: String)
        case variable(dataset: DatasetMeta, variable: VarMeta)
    }

    let id: String
    var kind: Kind
    var children: [OutlineNode] = []

    init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }

    var target: InspectTarget {
        switch kind {
        case .dataset(let ds):
            return .dataset(ds.filePath)
        case .group(let path, let isPlotableGroup, let groupPath, _):
            return .group(datasetPath: path, isPlotable: isPlotableGroup, groupPath: groupPath)
        case .variable(let ds, let v):
            return .variable(datasetPath: ds.filePath, variableName: v.name)
        }
    }
}

private final class KeyHandlingOutlineView: NSOutlineView {
    var onReturnPressed: (() -> Void)?
    var onCloseSelection: (() -> Void)?

    private func handleCloseShortcut(_ event: NSEvent) -> Bool {
        guard window?.firstResponder === self, numberOfSelectedRows > 0,
              event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
              event.keyCode == 51 || event.keyCode == 117 else { return false }
        if !event.isARepeat { onCloseSelection?() }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleCloseShortcut(event) || super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleCloseShortcut(event) { return }
        if event.keyCode == 36 || event.keyCode == 76 {
            onReturnPressed?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class SidebarOutlineCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("SidebarOutlineCell")

    private let iconImageView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let plottedDotView = NSView()
    private let detailField = NSTextField(labelWithString: "")
    private var detailMaxWidthConstraint: NSLayoutConstraint!

    private var isGroup = false
    private var isDataset = false
    private var isPlotable = false
    private var isPlotted = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            applyColors()
        }
    }

    private func setupViews() {
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconImageView.imageScaling = .scaleProportionallyDown

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.lineBreakMode = .byTruncatingMiddle
        titleField.maximumNumberOfLines = 1
        titleField.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        titleField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        plottedDotView.translatesAutoresizingMaskIntoConstraints = false
        plottedDotView.wantsLayer = true
        plottedDotView.layer?.cornerRadius = 3
        plottedDotView.isHidden = true

        detailField.translatesAutoresizingMaskIntoConstraints = false
        detailField.lineBreakMode = .byTruncatingTail
        detailField.maximumNumberOfLines = 1
        detailField.alignment = .right
        detailField.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        detailField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailField.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        addSubview(iconImageView)
        addSubview(titleField)
        addSubview(plottedDotView)
        addSubview(detailField)

        detailMaxWidthConstraint = detailField.widthAnchor.constraint(lessThanOrEqualToConstant: 115)

        NSLayoutConstraint.activate([
            iconImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 15),
            iconImageView.heightAnchor.constraint(equalToConstant: 15),

            titleField.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: 6),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),

            plottedDotView.leadingAnchor.constraint(equalTo: titleField.trailingAnchor, constant: 5),
            plottedDotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            plottedDotView.widthAnchor.constraint(equalToConstant: 6),
            plottedDotView.heightAnchor.constraint(equalToConstant: 6),

            detailField.leadingAnchor.constraint(greaterThanOrEqualTo: plottedDotView.trailingAnchor, constant: 8),
            detailField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            detailField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func configure(
        symbolName: String,
        title: String,
        detail: String,
        isGroup: Bool,
        isDataset: Bool,
        isPlotable: Bool,
        isPlotted: Bool,
        tooltip: String?
    ) {
        self.isGroup = isGroup
        self.isDataset = isDataset
        self.isPlotable = isPlotable
        self.isPlotted = isPlotted

        iconImageView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        iconImageView.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: isGroup ? 11 : 12.5,
            weight: (isDataset || isPlotted) ? .medium : .regular
        )

        titleField.stringValue = title
        if isGroup {
            titleField.font = .systemFont(ofSize: 11.5, weight: .medium)
            titleField.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            detailField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detailMaxWidthConstraint.isActive = false
        } else if isDataset {
            titleField.font = .systemFont(ofSize: 13, weight: .medium)
            titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detailField.setContentCompressionResistancePriority(.required, for: .horizontal)
            detailMaxWidthConstraint.isActive = false
        } else {
            titleField.font = .systemFont(ofSize: 13, weight: isPlotted ? .semibold : .regular)
            titleField.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            detailField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detailMaxWidthConstraint.isActive = true
        }

        detailField.stringValue = detail
        detailField.isHidden = detail.isEmpty
        plottedDotView.isHidden = !isPlotted
        self.toolTip = tooltip

        applyColors()
    }

    private func applyColors() {
        let emphasized = (backgroundStyle == .emphasized)
        if emphasized {
            titleField.textColor = .white
            detailField.textColor = NSColor.white.withAlphaComponent(0.85)
            iconImageView.contentTintColor = .white
            plottedDotView.layer?.backgroundColor = NSColor.white.cgColor
        } else {
            if isGroup {
                titleField.textColor = .secondaryLabelColor
                iconImageView.contentTintColor = .secondaryLabelColor
            } else if isDataset {
                titleField.textColor = .labelColor
                iconImageView.contentTintColor = .secondaryLabelColor
            } else {
                titleField.textColor = isPlotable ? .labelColor : .secondaryLabelColor
                iconImageView.contentTintColor = isPlotted ? .controlAccentColor : (isPlotable ? .labelColor : .secondaryLabelColor)
            }
            detailField.textColor = .secondaryLabelColor
            plottedDotView.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        }
    }
}

private struct NativeDatasetOutlineView: NSViewRepresentable {
    let workspace: WorkspaceManager
    let session: PlotSession
    let datasets: [DatasetMeta]
    let searchText: String
    let inspectedTarget: InspectTarget?
    let plottedDatasetPath: String?
    let plottedVariableName: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(workspace: workspace, session: session)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let outlineView = KeyHandlingOutlineView()
        outlineView.headerView = nil
        outlineView.style = .inset
        outlineView.usesAlternatingRowBackgroundColors = false
        outlineView.rowHeight = 26
        outlineView.intercellSpacing = NSSize(width: 0, height: 2)
        outlineView.indentationPerLevel = 14
        outlineView.allowsMultipleSelection = true
        outlineView.allowsEmptySelection = true
        outlineView.focusRingType = .none
        outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("MainColumn"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column

        let coordinator = context.coordinator
        coordinator.outlineView = outlineView
        outlineView.dataSource = coordinator
        outlineView.delegate = coordinator
        outlineView.target = coordinator
        outlineView.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        outlineView.onReturnPressed = { [weak coordinator] in
            coordinator?.handleReturnKey()
        }

        outlineView.onCloseSelection = { [weak coordinator] in
            coordinator?.closeSelection()
        }

        let menu = NSMenu()
        menu.delegate = coordinator
        outlineView.menu = menu

        scrollView.documentView = outlineView
        coordinator.update(
            datasets: datasets,
            searchText: searchText,
            inspectedTarget: inspectedTarget,
            plottedDatasetPath: plottedDatasetPath,
            plottedVariableName: plottedVariableName
        )
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(
            datasets: datasets,
            searchText: searchText,
            inspectedTarget: inspectedTarget,
            plottedDatasetPath: plottedDatasetPath,
            plottedVariableName: plottedVariableName
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        let workspace: WorkspaceManager
        let session: PlotSession
        weak var outlineView: KeyHandlingOutlineView?

        private var rootNodes: [OutlineNode] = []
        private var nodeCache: [String: OutlineNode] = [:]

        private var collapsedDatasetIDs: Set<String> = []
        private var collapsedGroupIDs: Set<String> = []
        private var expandedGroupIDs: Set<String> = []

        private var currentQuery = ""
        private var lastStructuralSignature = ""
        private var lastPlottedKey = ""
        private var isSyncingExpansion = false
        private var isSyncingSelection = false
        private var lastInspectedTarget: InspectTarget?

        init(workspace: WorkspaceManager, session: PlotSession) {
            self.workspace = workspace
            self.session = session
        }

        func update(
            datasets: [DatasetMeta],
            searchText: String,
            inspectedTarget: InspectTarget?,
            plottedDatasetPath: String?,
            plottedVariableName: String?
        ) {
            guard let outlineView else { return }

            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            currentQuery = query

            let structuralSig = query + "|" + datasets.map { "\($0.filePath):\($0.variables.count)" }.joined(separator: ";")
            let plottedKey = "\(plottedDatasetPath ?? "")::\(plottedVariableName ?? "")"

            let selectionChanged = inspectedTarget != lastInspectedTarget
            lastInspectedTarget = inspectedTarget
            if structuralSig != lastStructuralSignature {
                lastStructuralSignature = structuralSig
                lastPlottedKey = plottedKey
                rebuildTree(datasets: datasets, query: query)
                isSyncingSelection = true
                outlineView.deselectAll(nil)
                outlineView.reloadData()
                applyExpansionState()
                isSyncingSelection = false
                syncSelectionFromSwiftUI(inspectedTarget)
            } else {
                if plottedKey != lastPlottedKey {
                    lastPlottedKey = plottedKey
                    refreshVisibleRows()
                }
                if selectionChanged { syncSelectionFromSwiftUI(inspectedTarget) }
            }
        }

        private func cachedNode(id: String, kind: OutlineNode.Kind) -> OutlineNode {
            if let existing = nodeCache[id] {
                existing.kind = kind
                return existing
            }
            let created = OutlineNode(id: id, kind: kind)
            nodeCache[id] = created
            return created
        }

        private func rebuildTree(datasets: [DatasetMeta], query: String) {
            var nextRoots: [OutlineNode] = []
            var seenIDs: Set<String> = []

            for dataset in datasets {
                let plotables = dataset.plotableVariables.filter { matches($0, query: query) }
                let nonPlotables = dataset.nonPlotableVariables.filter { matches($0, query: query) }
                let matchesFile = query.isEmpty || !plotables.isEmpty || !nonPlotables.isEmpty || dataset.fileName.lowercased().contains(query)
                guard matchesFile else { continue }

                let dsID = "ds:\(dataset.filePath)"
                seenIDs.insert(dsID)
                let dsNode = cachedNode(id: dsID, kind: .dataset(dataset))
                var dsChildren: [OutlineNode] = []

                let showNonPlotables = !query.isEmpty || dataset.plotableVariables.isEmpty
                let sections: [(Bool, [VarMeta])] = showNonPlotables
                    ? [(true, plotables), (false, nonPlotables)]
                    : [(true, plotables)]
                for (isPlottable, variables) in sections {
                    let groups = Dictionary(grouping: variables, by: \.groupPath)
                    for path in groups.keys.sorted() {
                        guard let members = groups[path] else { continue }
                        // Flatten root plottable variables directly under the dataset node.
                        if isPlottable && path.isEmpty {
                            for variable in members {
                                let vID = "var:\(dataset.filePath)::\(variable.name)"
                                seenIDs.insert(vID)
                                dsChildren.append(cachedNode(id: vID, kind: .variable(dataset: dataset, variable: variable)))
                            }
                            continue
                        }
                        let id = "grp:\(isPlottable):\(dataset.filePath)::\(path)"
                        seenIDs.insert(id)
                        let category = isPlottable ? "Plottable Variables" : "Coordinates & Other"
                        let title = path.isEmpty ? category : path + (isPlottable ? "" : " · Other")
                        let group = cachedNode(id: id, kind: .group(
                            datasetPath: dataset.filePath, isPlotableGroup: isPlottable,
                            groupPath: path, title: "\(title) (\(members.count))"
                        ))
                        group.children = members.map { variable in
                            let vID = "var:\(dataset.filePath)::\(variable.name)"
                            seenIDs.insert(vID)
                            return cachedNode(id: vID, kind: .variable(dataset: dataset, variable: variable))
                        }
                        dsChildren.append(group)
                    }
                }

                dsNode.children = dsChildren
                nextRoots.append(dsNode)
            }

            rootNodes = nextRoots
            nodeCache = nodeCache.filter { seenIDs.contains($0.key) }
        }

        private func applyExpansionState() {
            guard let outlineView else { return }
            isSyncingExpansion = true
            defer { isSyncingExpansion = false }

            let forceExpand = !currentQuery.isEmpty
            for dsNode in rootNodes {
                let dsExpanded = forceExpand || !collapsedDatasetIDs.contains(dsNode.id)
                if dsExpanded {
                    outlineView.expandItem(dsNode)
                } else {
                    outlineView.collapseItem(dsNode)
                }
                for grpNode in dsNode.children {
                    if case .group(_, let isPlottable, let path, _) = grpNode.kind {
                        // Show the list of named groups before expanding hundreds of tracks.
                        let openByDefault = isPlottable && (path.isEmpty || dsNode.children.count == 1)
                        let grpExpanded = forceExpand || expandedGroupIDs.contains(grpNode.id)
                            || (openByDefault && !collapsedGroupIDs.contains(grpNode.id))
                        if grpExpanded {
                            outlineView.expandItem(grpNode)
                        } else {
                            outlineView.collapseItem(grpNode)
                        }
                    }
                }
            }
        }

        private func refreshVisibleRows() {
            guard let outlineView, outlineView.numberOfRows > 0 else { return }
            let rows = IndexSet(0..<outlineView.numberOfRows)
            let cols = IndexSet(integer: 0)
            outlineView.reloadData(forRowIndexes: rows, columnIndexes: cols)
        }

        private func syncSelectionFromSwiftUI(_ target: InspectTarget?) {
            guard let outlineView else { return }
            let desiredNode = findNode(for: target)
            // An Info link can select a variable in a collapsed group.
            if let desiredNode, let target, outlineView.row(forItem: desiredNode) < 0,
               let root = nodeCache["ds:\(target.datasetPath)"] {
                outlineView.expandItem(root)
                if let parent = root.children.first(where: { $0.children.contains(desiredNode) }) {
                    outlineView.expandItem(parent)
                }
            }
            let desiredRow = desiredNode.map { outlineView.row(forItem: $0) } ?? -1
            if desiredRow >= 0 && outlineView.selectedRowIndexes.contains(desiredRow) {
                return
            }
            isSyncingSelection = true
            defer { isSyncingSelection = false }
            if desiredRow >= 0 {
                outlineView.selectRowIndexes(IndexSet(integer: desiredRow), byExtendingSelection: false)
                outlineView.scrollRowToVisible(desiredRow)
            } else if target == nil {
                outlineView.deselectAll(nil)
            }
        }

        private func findNode(for target: InspectTarget?) -> OutlineNode? {
            guard let target else { return nil }
            switch target {
            case .dataset(let path):
                return nodeCache["ds:\(path)"]
            case .group(let path, _, _):
                return nodeCache["ds:\(path)"]?.children.first { $0.target == target }
            case .variable(let path, let name):
                return nodeCache["var:\(path)::\(name)"]
            }
        }

        // MARK: - NSOutlineViewDataSource

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            guard let node = item as? OutlineNode else {
                return rootNodes.count
            }
            return node.children.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            guard let node = item as? OutlineNode else {
                return rootNodes[index]
            }
            return node.children[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? OutlineNode else { return false }
            return !node.children.isEmpty
        }

        // MARK: - NSOutlineViewDelegate

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            item is OutlineNode
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? OutlineNode else { return nil }
            let cell = (outlineView.makeView(withIdentifier: SidebarOutlineCellView.reuseIdentifier, owner: nil) as? SidebarOutlineCellView)
                ?? SidebarOutlineCellView()
            cell.identifier = SidebarOutlineCellView.reuseIdentifier

            switch node.kind {
            case .dataset(let dataset):
                let pCount = dataset.plotableVariables.count
                let shownCount = pCount > 0 ? pCount : dataset.variables.count
                cell.configure(
                    symbolName: "doc.text",
                    title: dataset.fileName,
                    detail: "\(shownCount) var\(shownCount == 1 ? "" : "s")",
                    isGroup: false,
                    isDataset: true,
                    isPlotable: false,
                    isPlotted: false,
                    tooltip: dataset.filePath
                )
            case .group(_, let isPlotableGroup, _, let title):
                cell.configure(
                    symbolName: isPlotableGroup ? "square.grid.2x2" : "slider.horizontal.2.square",
                    title: title,
                    detail: "",
                    isGroup: true,
                    isDataset: false,
                    isPlotable: false,
                    isPlotted: false,
                    tooltip: nil
                )
            case .variable(let dataset, let variable):
                let isPlotted = (session.datasetPath == dataset.filePath && session.variableName == variable.name)
                let tip = variable.unsupportedReason.isEmpty
                    ? "\(variable.displayTitle) (Double-click to plot)"
                    : variable.unsupportedReason
                cell.configure(
                    symbolName: iconName(for: variable),
                    title: variable.shortName,
                    detail: inlineSummary(for: variable),
                    isGroup: false,
                    isDataset: false,
                    isPlotable: variable.isPlottable,
                    isPlotted: isPlotted,
                    tooltip: "\(variable.name)\n\(tip)"
                )
            }
            return cell
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let outlineView else { return }
            let row = outlineView.selectedRow
            guard row >= 0, let node = outlineView.item(atRow: row) as? OutlineNode else { return }
            let kind = node.kind
            DispatchQueue.main.async { [weak self] in
                guard let self, let outline = self.outlineView,
                      outline.selectedRow == row, outline.item(atRow: row) as? OutlineNode === node else { return }
                switch kind {
                case .dataset(let dataset):
                    self.workspace.inspectDataset(path: dataset.filePath, inSession: self.session.id, switchToInfoTab: true)
                case .group(let datasetPath, let isPlotableGroup, let groupPath, _):
                    self.workspace.inspectGroup(datasetPath: datasetPath, isPlotable: isPlotableGroup, groupPath: groupPath, inSession: self.session.id, switchToInfoTab: true)
                case .variable(let dataset, let variable):
                    self.workspace.inspectVariable(
                        datasetPath: dataset.filePath,
                        varName: variable.name,
                        inSession: self.session.id,
                        switchToInfoTab: true
                    )
                }
            }
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            guard !isSyncingExpansion, currentQuery.isEmpty,
                  let node = notification.userInfo?["NSObject"] as? OutlineNode else {
                return
            }
            switch node.kind {
            case .dataset:
                collapsedDatasetIDs.remove(node.id)
            case .group:
                expandedGroupIDs.insert(node.id)
                collapsedGroupIDs.remove(node.id)
            case .variable:
                break
            }
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            guard !isSyncingExpansion, currentQuery.isEmpty,
                  let node = notification.userInfo?["NSObject"] as? OutlineNode else {
                return
            }
            switch node.kind {
            case .dataset:
                collapsedDatasetIDs.insert(node.id)
            case .group:
                collapsedGroupIDs.insert(node.id)
                expandedGroupIDs.remove(node.id)
            case .variable:
                break
            }
        }

        // MARK: - Actions

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let outlineView else { return }
            let row = outlineView.clickedRow >= 0 ? outlineView.clickedRow : outlineView.selectedRow
            guard row >= 0, let node = outlineView.item(atRow: row) as? OutlineNode else { return }
            activateNode(node, openInNewWorkspace: NSEvent.modifierFlags.contains(.command), toggleExpandOnContainers: true)
        }

        func handleReturnKey() {
            guard let outlineView else { return }
            let row = outlineView.selectedRow
            guard row >= 0, let node = outlineView.item(atRow: row) as? OutlineNode else { return }
            activateNode(node, openInNewWorkspace: NSEvent.modifierFlags.contains(.command), toggleExpandOnContainers: false)
        }

        private func activateNode(_ node: OutlineNode, openInNewWorkspace: Bool, toggleExpandOnContainers: Bool) {
            guard let outlineView else { return }
            switch node.kind {
            case .variable(let dataset, let variable):
                if variable.isPlottable {
                    Task {
                        await workspace.selectVariable(
                            datasetPath: dataset.filePath,
                            varName: variable.name,
                            inSession: session.id,
                            openInNewWorkspace: openInNewWorkspace
                        )
                    }
                } else {
                    workspace.inspectVariable(
                        datasetPath: dataset.filePath,
                        varName: variable.name,
                        inSession: session.id,
                        switchToInfoTab: true
                    )
                }
            case .dataset, .group:
                if toggleExpandOnContainers {
                    if outlineView.isItemExpanded(node) {
                        outlineView.collapseItem(node)
                    } else {
                        outlineView.expandItem(node)
                    }
                }
            }
        }

        // MARK: - Context Menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let outlineView else { return }
            let row = outlineView.clickedRow
            guard row >= 0, let node = outlineView.item(atRow: row) as? OutlineNode else { return }

            if !outlineView.selectedRowIndexes.contains(row) {
                outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }

            if outlineView.numberOfSelectedRows > 1 {
                addCloseItem(to: menu)
                return
            }

            switch node.kind {
            case .dataset(let dataset):
                let inspectItem = NSMenuItem(title: "Inspect File Info", action: #selector(menuInspectDataset(_:)), keyEquivalent: "")
                inspectItem.target = self
                inspectItem.representedObject = dataset.filePath
                menu.addItem(inspectItem)

                let cdlItem = NSMenuItem(title: "View CDL…", action: #selector(menuShowCDL(_:)), keyEquivalent: "")
                cdlItem.target = self
                cdlItem.representedObject = dataset.filePath
                menu.addItem(cdlItem)

                if workspace.remoteConnection == nil {
                    menu.addItem(.separator())

                    let finderItem = NSMenuItem(title: "Reveal in Finder", action: #selector(menuRevealInFinder(_:)), keyEquivalent: "")
                    finderItem.target = self
                    finderItem.representedObject = dataset.filePath
                    menu.addItem(finderItem)
                }

            case .variable(let dataset, let variable):
                let ctx = VariableMenuContext(datasetPath: dataset.filePath, variableName: variable.name)
                if variable.isPlottable {
                    let plotItem = NSMenuItem(title: WorkspaceDestination.preferred == .tab ? "Plot in Active Tab" : "Plot in Active Window", action: #selector(menuPlotHere(_:)), keyEquivalent: "")
                    plotItem.target = self
                    plotItem.representedObject = ctx
                    menu.addItem(plotItem)

                    let newWorkspaceItem = NSMenuItem(title: WorkspaceDestination.preferred.openTitle, action: #selector(menuPlotNewWorkspace(_:)), keyEquivalent: "")
                    newWorkspaceItem.target = self
                    newWorkspaceItem.representedObject = ctx
                    menu.addItem(newWorkspaceItem)

                    menu.addItem(.separator())
                }

                let inspectItem = NSMenuItem(title: "Inspect Info", action: #selector(menuInspectVariable(_:)), keyEquivalent: "")
                inspectItem.target = self
                inspectItem.representedObject = ctx
                menu.addItem(inspectItem)

                let cdlItem = NSMenuItem(title: "View CDL…", action: #selector(menuShowCDL(_:)), keyEquivalent: "")
                cdlItem.target = self
                cdlItem.representedObject = dataset.filePath
                menu.addItem(cdlItem)

            case .group(let datasetPath, _, _, _):
                let cdlItem = NSMenuItem(title: "View CDL…", action: #selector(menuShowCDL(_:)), keyEquivalent: "")
                cdlItem.target = self
                cdlItem.representedObject = datasetPath
                menu.addItem(cdlItem)
            }
            menu.addItem(.separator())
            addCloseItem(to: menu)
        }

        @objc private func menuInspectDataset(_ sender: NSMenuItem) {
            guard let path = sender.representedObject as? String else { return }
            workspace.inspectDataset(path: path, inSession: session.id, switchToInfoTab: true)
        }

        @objc private func menuInspectVariable(_ sender: NSMenuItem) {
            guard let ctx = sender.representedObject as? VariableMenuContext else { return }
            workspace.inspectVariable(datasetPath: ctx.datasetPath, varName: ctx.variableName, inSession: session.id, switchToInfoTab: true)
        }

        @objc private func menuPlotHere(_ sender: NSMenuItem) {
            guard let ctx = sender.representedObject as? VariableMenuContext else { return }
            Task {
                await workspace.selectVariable(datasetPath: ctx.datasetPath, varName: ctx.variableName, inSession: session.id, openInNewWorkspace: false)
            }
        }

        @objc private func menuPlotNewWorkspace(_ sender: NSMenuItem) {
            guard let ctx = sender.representedObject as? VariableMenuContext else { return }
            Task {
                await workspace.selectVariable(datasetPath: ctx.datasetPath, varName: ctx.variableName, inSession: session.id, openInNewWorkspace: true)
            }
        }

        @objc private func menuShowCDL(_ sender: NSMenuItem) {
            guard let path = sender.representedObject as? String else { return }
            workspace.openStructureSheet(datasetPath: path, inSession: session.id)
        }

        @objc private func menuRevealInFinder(_ sender: NSMenuItem) {
            guard let path = sender.representedObject as? String else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }

        private var selectedPaths: Set<String> {
            guard let outlineView else { return [] }
            return Set(outlineView.selectedRowIndexes.compactMap {
                (outlineView.item(atRow: $0) as? OutlineNode)?.target.datasetPath
            })
        }

        private func addCloseItem(to menu: NSMenu) {
            let count = selectedPaths.count
            let title = count > 1 ? "Close \(count) Datasets" : "Close Dataset"
            let item = NSMenuItem(title: title, action: #selector(closeSelection), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        @objc func closeSelection() {
            workspace.closeDatasets(paths: selectedPaths)
        }

        // MARK: - Helpers

        private func matches(_ variable: VarMeta, query: String) -> Bool {
            guard !query.isEmpty else { return true }
            if variable.name.lowercased().contains(query) || variable.displayTitle.lowercased().contains(query) {
                return true
            }
            return variable.attrs.contains {
                $0.key.lowercased().contains(query) || $0.value.lowercased().contains(query)
            }
        }

        private func iconName(for variable: VarMeta) -> String {
            guard variable.isPlottable else {
                return variable.dimensions.count == 1 ? "ruler" : "slider.horizontal.2.square"
            }
            if variable.isTrack { return "point.3.connected.trianglepath.dotted" }
            if variable.isCategorical {
                return "square.grid.3x3.topleft.filled"
            }
            if !variable.sliceDims.isEmpty {
                return "square.stack.3d.up"
            }
            return variable.isGeographic ? "map" : "squareshape.split.3x3"
        }

        private func inlineSummary(for variable: VarMeta) -> String {
            if variable.shape.isEmpty {
                return variable.dtype.isEmpty ? "scalar" : variable.dtype
            }
            let shapeText = variable.shape.map(String.init).joined(separator: "×")
            if variable.isCategorical && !variable.flagValues.isEmpty {
                return "\(shapeText) · \(variable.flagValues.count) flags"
            }
            let unit = variable.units.trimmingCharacters(in: .whitespacesAndNewlines)
            if unit.isEmpty || (variable.isCategorical && ["1", "none", "unitless", "-"].contains(unit.lowercased())) {
                return shapeText
            }
            return "\(shapeText) · \(unit)"
        }
    }
}

private final class VariableMenuContext: NSObject {
    let datasetPath: String
    let variableName: String

    init(datasetPath: String, variableName: String) {
        self.datasetPath = datasetPath
        self.variableName = variableName
    }
}
