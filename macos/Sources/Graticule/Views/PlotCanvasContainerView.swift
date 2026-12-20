import SwiftUI

private struct AdaptiveGlassBackground: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape
                        .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.10), radius: 10, y: 3)
        }
    }
}

struct PlotCanvasContainerView: View {
    @Environment(\.displayScale) private var displayScale
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var session: PlotSession

    var body: some View {
        VStack(spacing: 0) {
            if session.regionHistory.isDrilledDown {
                RegionBreadcrumbBar(workspace: workspace, session: session)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
            }
            Group {
                if let render = session.currentRender {
                    MapCanvasView(
                        imagePath: render.imagePath,
                        geometry: CanvasGeometry(render.resolvedConfig),
                        mapBbox: render.mapBbox,
                        hoverGrid: session.hoverGrid,
                        interactionMode: session.interactionMode,
                        fitRequestToken: session.fitRequestToken,
                        actualSizeRequestToken: session.actualSizeRequestToken,
                        onHoverCoordinate: { coord in
                            session.readout.position = coord
                        },
                        onZoomChanged: { scale in
                            if session.readout.zoomScale != scale {
                                session.readout.zoomScale = scale
                            }
                        },
                        onBoxSelected: { u0, v0, u1, v1, forceNewWorkspace, exact in
                            Task {
                                await workspace.handleBoxSelection(
                                    inSession: session.id,
                                    u0: u0,
                                    v0: v0,
                                    u1: u1,
                                    v1: v1,
                                    forceNewWorkspace: forceNewWorkspace,
                                    exact: exact
                                )
                            }
                        },
                        onCopyImage: {
                            workspace.copyCurrentImage(for: session.id)
                        }
                    )
                } else if session.isRendering {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.regular)
                        Text("Preparing map…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if workspace.datasets.isEmpty {
                    emptyStateView
                } else {
                    noActivePlotView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                GeometryReader { proxy in
                    let pixels = [proxy.size.width, proxy.size.height].map { Int(($0 * displayScale).rounded()) }
                    Color.clear
                        .onAppear { updateCanvasSize(pixels) }
                        .onChange(of: pixels) { updateCanvasSize($0) }
                }
            }
            .overlay(alignment: .top) {
                if let error = session.errorMessage ?? workspace.backendError {
                    errorBanner(error) {
                        if session.errorMessage != nil {
                            session.errorMessage = nil
                        } else {
                            workspace.backendError = nil
                        }
                    }
                    .padding(10)
                }
            }

            if session.config != nil {
                let variable = workspace.variable(named: session.variableName, inDataset: session.datasetPath)
                let sliceDims = variable?.sliceDims ?? []
                if !sliceDims.isEmpty, let dataset = workspace.dataset(for: session.datasetPath) {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(sliceDims, id: \.self) { dim in
                            sliceRow(dim: dim, dataset: dataset)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
                }
            }
            Divider()
            canvasStatusBar
        }
    }

    private func updateCanvasSize(_ pixels: [Int]) {
        // Resizing the native view never starts a new GMT render.
        if pixels.allSatisfy({ $0 > 0 }) { session.canvasPixels = pixels }
    }

    @ViewBuilder
    private var noActivePlotView: some View {
        let inspectedPath = session.inspectedTarget?.datasetPath ?? workspace.datasets.first?.filePath
        AdaptiveEmptyState(
            "Select a Variable to Plot",
            systemImage: "map",
            description: "Double-click a plottable variable in the sidebar to render. Single-click any file or variable to inspect metadata."
        ) {
            if let path = inspectedPath {
                if let variable = workspace.variable(named: session.inspectedTarget?.variableName, inDataset: path),
                   variable.isPlottable {
                    Button("Plot \(variable.shortName)") {
                        Task {
                            await workspace.selectVariable(datasetPath: path, varName: variable.name,
                                                           inSession: session.id, openInNewWorkspace: false)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("View CDL") {
                    workspace.openStructureSheet(datasetPath: path, inSession: session.id)
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyStateView: some View {
        AdaptiveEmptyState(
            "Open a NetCDF or GMT Grid",
            systemImage: "globe.asia.australia",
            description: "Drop .nc, .nc4, .cdf, .grd, .h5, or .npz files here, or open from Finder."
        ) {
            Button("Open Dataset…") {
                workspace.openFileDialog(in: session.id)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("o", modifiers: .command)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func errorBanner(_ message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.orange.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
    }

    @ViewBuilder
    private var canvasStatusBar: some View {
        let variable = workspace.variable(named: session.variableName, inDataset: session.datasetPath)
        let isGeo = session.config?.isGeographic ?? true

        CanvasStatus(
            readout: session.readout, rpc: workspace.rpc, render: session.currentRender,
            variable: variable, isGeographic: isGeo, isRendering: session.isRendering,
            status: session.statusText
        )
        .padding(.horizontal, 14)
        .frame(height: 32)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    @ViewBuilder
    private func sliceRow(dim: String, dataset: DatasetMeta) -> some View {
        let size = max(1, dataset.dimensions[dim] ?? 1)
        let maxIdx = max(0, size - 1)
        let currentIndex = session.config?.sliceIndices[dim] ?? 0
        let coordLabels = dataset.dimensionCoords[dim] ?? []
        let displayLabel = coordLabels.indices.contains(currentIndex) ? coordLabels[currentIndex] : "\(currentIndex)"

        HStack(spacing: 8) {
            Text(dim)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minWidth: 46, alignment: .leading)

            Button {
                updateSlice(dim: dim, newIndex: max(0, currentIndex - 1), renderNow: true)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption2.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .disabled(currentIndex <= 0)

            Slider(
                value: Binding(
                    get: { Double(currentIndex) },
                    set: { newVal in
                        let idx = Int(newVal.rounded())
                        session.config?.sliceIndices[dim] = idx
                    }
                ),
                in: 0...Double(max(1, maxIdx)),
                step: 1,
                onEditingChanged: { editing in
                    if !editing {
                        session.scheduleRender(delayMs: 40)
                    }
                }
            )
            .disabled(maxIdx == 0)

            Button {
                updateSlice(dim: dim, newIndex: min(maxIdx, currentIndex + 1), renderNow: true)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .disabled(currentIndex >= maxIdx)

            Text("\(displayLabel) (\(currentIndex)/\(maxIdx))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
                .frame(minWidth: 110, alignment: .trailing)
        }
    }

    private func updateSlice(dim: String, newIndex: Int, renderNow: Bool) {
        session.config?.sliceIndices[dim] = newIndex
        if renderNow {
            session.scheduleRender(delayMs: 40)
        }
    }
}

private struct CanvasStatus: View {
    @ObservedObject var readout: CanvasReadout
    let rpc: RPCClient
    let render: RenderResult?
    let variable: VarMeta?
    let isGeographic: Bool
    let isRendering: Bool
    let status: String
    @State private var sample: Double?
    @State private var hideTime = false

    var body: some View {
        HStack(spacing: 10) {
            if let p = readout.position {
                Text(isGeographic
                     ? String(format: "Lon %.3f°  Lat %.3f°", p.lon, p.lat)
                     : String(format: "X %.4g  Y %.4g", p.lon, p.lat))
                if let variable, !isRendering {
                    Divider().frame(height: 12)
                    let value = sample.map { String(format: "%.6g", $0) } ?? "—"
                    let unit = sample == nil || variable.units == "1" ? "" : " \(variable.units)"
                    Text("\(variable.shortName) \(value)\(unit)")
                        .truncationMode(.head)
                        .help("Nearest source value at the displayed coordinates, before cartographic masking.")
                }
            } else if let region = render?.resolvedConfig.region, region.count == 4 {
                Text(RegionEntry.formatRegionLabel(region, isGeographic: isGeographic))
            }
            Spacer(minLength: 4)
            if isRendering { ProgressView().controlSize(.small) }
            if !hideTime { Text(status).foregroundStyle(.secondary).layoutPriority(-1) }
            if render != nil {
                Text(String(format: "Zoom %.0f%%", readout.zoomScale * 100))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .frame(minHeight: 16)
        .font(.caption.monospacedDigit())
        .task(id: readout.position) {
            sample = nil
            guard let p = readout.position, let config = render?.resolvedConfig,
                  !config.gridSpec.isEmpty, !isRendering else { return }
            do {
                try await Task.sleep(for: .milliseconds(140))
                let value = try await rpc.sampleValue(at: p, config: config)
                if !Task.isCancelled { sample = value }
            } catch {
                // A cancelled lookup or unavailable source leaves the readout empty.
            }
        }
        .task(id: status) {
            hideTime = false
            guard status.hasPrefix("Rendered in ") else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { withAnimation { hideTime = true } }
        }
    }
}

struct RegionBreadcrumbBar: View {
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var session: PlotSession

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                Button {
                    Task { await session.navigateBack() }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!session.regionHistory.canGoBack)
                .help("Back (⌘[)")

                Button {
                    Task { await session.navigateForward() }
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!session.regionHistory.canGoForward)
                .help("Forward (⌘])")
            }
            .buttonStyle(.borderless)

            Divider()
                .frame(height: 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    let entries = session.regionHistory.entries
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        let isCurrent = index == session.regionHistory.currentIndex
                        Button {
                            Task { await session.jumpToHistory(index: index) }
                        } label: {
                            Text(entry.label)
                                .font(.caption)
                                .fontWeight(isCurrent ? .semibold : .regular)
                                .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(isCurrent ? Color.accentColor.opacity(0.12) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            if let region = session.config?.region {
                Button {
                    Task {
                        await workspace.applySubregion(
                            inSession: session.id,
                            region: region,
                            label: session.regionHistory.current?.label,
                            explicitProjection: session.config?.projectionMode == "manual" ? session.config?.projection : nil,
                            openInNewWorkspace: true
                        )
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Open current region in a new \(WorkspaceDestination.preferred.noun)")
            }

            Button {
                Task { await session.resetRegionToFullExtent() }
            } label: {
                Label("Full Extent", systemImage: "arrow.counterclockwise")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Reset to Full Dataset Extent (⇧⌘0)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .modifier(AdaptiveGlassBackground(cornerRadius: 10))
    }
}
