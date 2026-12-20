import AppKit
import Combine
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum QuickImageExporter {
    enum ExportError: LocalizedError {
        case missingSourceImage
        case unsupportedFormat(String)
        case encodingFailed(String)

        var errorDescription: String? {
            switch self {
            case .missingSourceImage:
                return "Current rendered image is no longer available."
            case .unsupportedFormat(let ext):
                return "Unsupported quick export format: .\(ext)"
            case .encodingFailed(let reason):
                return "Image encoding failed: \(reason)"
            }
        }
    }

    static func exportPreviewImage(from sourcePath: String, to destinationURL: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcePath) else {
            throw ExportError.missingSourceImage
        }
        let ext = destinationURL.pathExtension.lowercased()
        if ext.isEmpty || ext == "png" {
            let data = try Data(contentsOf: URL(fileURLWithPath: sourcePath))
            try data.write(to: destinationURL, options: .atomic)
            return
        }
        let targetType: UTType
        switch ext {
        case "jpg", "jpeg":
            targetType = .jpeg
        case "tif", "tiff":
            targetType = .tiff
        default:
            throw ExportError.unsupportedFormat(ext)
        }
        let srcURL = URL(fileURLWithPath: sourcePath)
        guard let source = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ExportError.encodingFailed("Could not read rendered PNG.")
        }
        guard let dest = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            targetType.identifier as CFString,
            1,
            nil
        ) else {
            throw ExportError.encodingFailed("Could not create destination image.")
        }
        let props: CFDictionary? = (targetType == .jpeg)
            ? [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
            : nil
        CGImageDestinationAddImage(dest, cgImage, props)
        guard CGImageDestinationFinalize(dest) else {
            throw ExportError.encodingFailed("Failed to finalize \(ext.uppercased()) output.")
        }
    }

    static func copyImageToPasteboard(from sourcePath: String) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcePath) else {
            throw ExportError.missingSourceImage
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: sourcePath))
        guard let image = NSImage(data: data) else {
            throw ExportError.encodingFailed("Could not decode rendered image.")
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        if let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        return pb.writeObjects([item])
    }
}

enum WorkspaceDestination {
    case window, tab

    static var preferred: Self {
        if #available(macOS 14.0, *) { return .tab }
        return .window
    }

    var newTitle: String { self == .tab ? "New Tab" : "New Window" }
    var currentTitle: String { self == .tab ? "Current Tab" : "Current Window" }
    var openTitle: String { self == .tab ? "Open in New Tab" : "Open in New Window" }
    var noun: String { self == .tab ? "tab" : "window" }
}

enum InteractionMode: String, CaseIterable, Sendable {
    case pan
    case select
}

/// Mouse motion updates only the readout, not the sidebar or inspector.
@MainActor
final class CanvasReadout: ObservableObject {
    @Published var position: HoverPosition?
    @Published var zoomScale: Double = 1
}

/// Only previews are replaceable. Exports and scripts use their own RPC calls.
@MainActor
final class PreviewQueue {
    private var running = false
    private var pending: (() async -> Void)?

    func submit(_ job: @escaping () async -> Void) async {
        pending = job
        guard !running else { return }
        running = true
        defer { running = false }
        while let next = pending {
            pending = nil
            await next()
        }
    }

    func discardPending() { pending = nil }
}

@MainActor
final class PlotSession: ObservableObject, Identifiable {
    let id: UUID
    @Published var datasetPath: String?
    @Published var variableName: String?
    @Published var inspectedTarget: InspectTarget?
    @Published var structureSheetDatasetPath: String?
    @Published var config: PlotConfig?
    @Published var recommendedProjections: [ProjectionOption] = []
    @Published var regionHistory = RegionHistoryStack()
    @Published var currentRender: RenderResult? {
        didSet { readout.position = nil }
    }
    @Published var hoverGrid: HoverGrid?
    let readout = CanvasReadout()
    @Published var interactionMode: InteractionMode = .pan
    @Published var isRendering: Bool = false
    @Published var errorMessage: String?
    @Published var statusText: String = "Ready"
    @Published var fitRequestToken: Int = 0
    @Published var actualSizeRequestToken: Int = 0
    @Published var selectedInspectorTab: InspectorTab = .info
    weak var window: NSWindow?

    var canvasPixels: [Int]?
    private let previews = PreviewQueue()
    private var debounceTask: Task<Void, Never>?
    private var renderGeneration: Int = 0
    private weak var workspace: WorkspaceManager?

    init(id: UUID = UUID(), workspace: WorkspaceManager? = nil) {
        self.id = id
        self.workspace = workspace
    }

    func attach(workspace: WorkspaceManager) {
        self.workspace = workspace
    }

    func invalidatePreview() {
        debounceTask?.cancel()
        previews.discardPending()
        renderGeneration += 1
        isRendering = false
    }

    func scheduleRender(delayMs: Int = 350) {
        invalidatePreview()
        debounceTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            await self.renderNow()
        }
    }

    func renderNow() async {
        debounceTask?.cancel()
        guard let config else { return }
        renderGeneration += 1
        let generation = renderGeneration
        isRendering = true
        errorMessage = nil
        statusText = "Rendering…"

        await previews.submit { [weak self] in
            await self?.performPreview(config, generation: generation)
        }
    }

    private func performPreview(_ config: PlotConfig, generation myGen: Int) async {
        guard let workspace else { return }
        do {
            let result = try await workspace.rpc.render(config: config, canvasPixels: canvasPixels)
            guard myGen == renderGeneration else { return }
            applyRenderResult(result, styleSignature: config.styleSignature)
        } catch {
            guard myGen == renderGeneration else { return }
            isRendering = false
            // Never show the previous variable under a new title after a failed selection.
            if currentRender?.resolvedConfig.variableName != config.variableName ||
                currentRender?.resolvedConfig.sourcePath != config.sourcePath {
                currentRender = nil
                hoverGrid = nil
            }
            errorMessage = error.localizedDescription
            statusText = "Render failed"
        }
    }

    func applyRenderResult(_ result: RenderResult, styleSignature: String, customMessage: String? = nil) {
        currentRender = result
        hoverGrid = HoverGrid(base64: result.hoverB64, size: result.hoverGridSize)
        if var cfg = config {
            cfg.region = result.resolvedConfig.region
            cfg.projection = result.resolvedConfig.projection
            self.config = cfg
        }
        regionHistory.updateCurrentRender(result, styleSignature: styleSignature)
        isRendering = false
        errorMessage = nil
        if let result = currentRender, customMessage == nil {
            let suffix = result.executedOn == "slurm" ? " (Slurm)" : ""
            statusText = String(format: "Rendered in %.2fs%@", result.elapsedSec, suffix)
        } else {
            statusText = customMessage ?? String(format: "Rendered in %.2fs", result.elapsedSec)
        }
    }

    func refreshRecommendations() async {
        guard let config, let workspace else { return }
        let varMeta = workspace.variable(named: config.variableName, inDataset: config.sourcePath)
        do {
            let options = try await workspace.rpc.recommendProjections(
                region: config.region,
                varName: config.variableName,
                varAttrs: varMeta?.attrsDictionary ?? ["description": config.variableDescription],
                isGeographic: config.isGeographic,
                isTrack: varMeta?.isTrack == true
            )
            guard self.config == config else { return }
            recommendedProjections = options
            if config.projectionMode == "auto", let first = options.first {
                self.config?.projection = first.code
            }
        } catch {
            // Keep existing projections if recommendation lookup fails transiently.
        }
    }

    func resetRegionToFullExtent() async {
        guard let workspace,
              let datasetPath,
              let variableName,
              let varMeta = workspace.variable(named: variableName, inDataset: datasetPath),
              let x = varMeta.xRange,
              let y = varMeta.yRange else {
            return
        }
        invalidatePreview()
        let fullRegion = [x[0], x[1], y[0], y[1]]
        config?.region = fullRegion
        config?.title = varMeta.displayTitle
        await refreshRecommendations()
        if let cfg = config {
            regionHistory.reset(root: RegionEntry(
                label: "Full Extent",
                region: cfg.region,
                projection: cfg.projection,
                projectionMode: cfg.projectionMode,
                title: cfg.title
            ))
        }
        await renderNow()
    }

    func applyHistoryEntry(_ entry: RegionEntry) async {
        guard var cfg = config else { return }
        cfg.region = entry.region
        cfg.projection = entry.projection
        cfg.projectionMode = entry.projectionMode
        cfg.title = entry.title
        invalidatePreview()
        config = cfg
        await refreshRecommendations()

        if let cached = entry.cachedRender,
           entry.cacheStyleSignature == cfg.styleSignature,
           cached.resolvedConfig.projection == config?.projection,
           cached.resolvedConfig.region == config?.region,
           FileManager.default.fileExists(atPath: cached.imagePath) {
            invalidatePreview()
            currentRender = cached
            hoverGrid = HoverGrid(base64: cached.hoverB64, size: cached.hoverGridSize)
            isRendering = false
            errorMessage = nil
            statusText = "Restored from cache"
            return
        }
        await renderNow()
    }

    func navigateBack() async {
        guard let entry = regionHistory.goBack() else { return }
        await applyHistoryEntry(entry)
    }

    func navigateForward() async {
        guard let entry = regionHistory.goForward() else { return }
        await applyHistoryEntry(entry)
    }

    func jumpToHistory(index: Int) async {
        guard let entry = regionHistory.jump(to: index) else { return }
        await applyHistoryEntry(entry)
    }
}

