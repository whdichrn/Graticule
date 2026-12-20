import AppKit
import SwiftUI

struct HoverPosition: Equatable, Sendable {
    let lon: Double
    let lat: Double
    let toleranceX: Double
    let toleranceY: Double
}

struct CanvasGeometry: Equatable {
    let source: String
    let variable: String
    let region: [Double]?
    let projection: String

    init(_ config: PlotConfig) {
        source = config.sourcePath
        variable = config.variableName
        region = config.region
        projection = config.projection
    }
}

struct MapCanvasView: NSViewRepresentable {
    let imagePath: String?
    let geometry: CanvasGeometry
    let mapBbox: [Double]?
    let hoverGrid: HoverGrid?
    let interactionMode: InteractionMode
    let fitRequestToken: Int
    let actualSizeRequestToken: Int
    let onHoverCoordinate: @MainActor (HoverPosition?) -> Void
    let onZoomChanged: @MainActor (Double) -> Void
    let onBoxSelected: @MainActor (_ u0: Double, _ v0: Double, _ u1: Double, _ v1: Double, _ forceNewWorkspace: Bool, _ exact: Bool) -> Void
    var onCopyImage: @MainActor () -> Void = {}

    func makeNSView(context: Context) -> MapCanvasNSView {
        let view = MapCanvasNSView()
        view.onHoverCoordinate = onHoverCoordinate
        view.onZoomChanged = onZoomChanged
        view.onBoxSelected = onBoxSelected
        view.onCopyImage = onCopyImage
        return view
    }

    func updateNSView(_ nsView: MapCanvasNSView, context: Context) {
        nsView.onHoverCoordinate = onHoverCoordinate
        nsView.onZoomChanged = onZoomChanged
        nsView.onBoxSelected = onBoxSelected
        nsView.onCopyImage = onCopyImage
        nsView.hoverGrid = hoverGrid
        nsView.setInteractionMode(interactionMode)
        nsView.updateImage(path: imagePath, geometry: geometry, bbox: mapBbox)
        nsView.handleViewRequests(fitToken: fitRequestToken, actualToken: actualSizeRequestToken)
    }
}

@MainActor
final class MapCanvasNSView: NSView, NSUserInterfaceValidations {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    var onCopyImage: () -> Void = {}

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return loadedImagePath != nil
        }
        return false
    }

    @objc func copy(_ sender: Any?) {
        guard loadedImagePath != nil else { return }
        onCopyImage()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayers()
    }

    private let paper = CALayer()
    private let selection = CALayer()

    override var wantsUpdateLayer: Bool { true }

    private func configureLayers() {
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        clipsToBounds = true
        paper.backgroundColor = NSColor.white.cgColor
        paper.minificationFilter = .trilinear
        paper.shadowOpacity = 0.14
        paper.shadowRadius = 5
        paper.shadowOffset = CGSize(width: 0, height: 2)
        selection.borderWidth = 1.5
    }

    var onHoverCoordinate: (HoverPosition?) -> Void = { _ in }
    var onZoomChanged: (Double) -> Void = { _ in }
    var onBoxSelected: (Double, Double, Double, Double, Bool, Bool) -> Void = { _, _, _, _, _, _ in }

    var hoverGrid: HoverGrid?
    var mapBbox: [Double]?

    private var geometry: CanvasGeometry?
    private var loadedImagePath: String?
    private var cgImage: CGImage?
    private var imageSize: CGSize = .zero
    private var scale: CGFloat = 1.0
    private var offset: CGPoint = .zero
    private var hasInitializedFit = false
    private var followsWindowSize = true

    private var interactionMode: InteractionMode = .pan
    private var isDraggingPan = false
    private var lastPanPoint: CGPoint = .zero
    private var isBoxSelecting = false
    private var boxStartPoint: CGPoint = .zero
    private var boxCurrentPoint: CGPoint = .zero
    private var boxSelectionForceNewWorkspace = false
    private var boxSelectionExact = false

    private var lastFitToken: Int = 0
    private var lastActualToken: Int = 0
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // .inVisibleRect follows changes to the canvas automatically.
        guard trackingArea == nil else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let cursor: NSCursor = interactionMode == .select ? .crosshair : (isDraggingPan ? .closedHand : .openHand)
        addCursorRect(bounds, cursor: cursor)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let resized = newSize != bounds.size
        super.setFrameSize(newSize)
        if resized && cgImage != nil && (followsWindowSize || !hasInitializedFit) {
            fitInView()
        }
    }

    func setInteractionMode(_ mode: InteractionMode) {
        guard interactionMode != mode else { return }
        interactionMode = mode
        isBoxSelecting = false
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    func updateImage(path: String?, geometry: CanvasGeometry, bbox: [Double]?) {
        guard path != loadedImagePath else { return }
        isBoxSelecting = false
        let oldBox = mapBbox
        let keepView = hasInitializedFit && self.geometry == geometry
        self.geometry = geometry
        mapBbox = bbox
        loadedImagePath = path
        guard let path,
              let nsImage = NSImage(contentsOfFile: path),
              let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            cgImage = nil
            imageSize = .zero
            hasInitializedFit = false
            needsDisplay = true
            return
        }
        cgImage = cg
        imageSize = CGSize(width: cg.width, height: cg.height)
        if keepView, let oldBox, let bbox, oldBox.count == 4, bbox.count == 4,
           oldBox[2] > oldBox[0], bbox[2] > bbox[0] {
            // Anchor to the map frame, since title and colorbar margins can change.
            let previousScale = scale
            scale *= (oldBox[2] - oldBox[0]) / (bbox[2] - bbox[0])
            offset.x += oldBox[0] * previousScale - bbox[0] * scale
            offset.y += oldBox[1] * previousScale - bbox[1] * scale
            onZoomChanged(Double(scale))
        } else {
            fitInView()
        }
        needsDisplay = true
    }

    func handleViewRequests(fitToken: Int, actualToken: Int) {
        if fitToken != lastFitToken {
            lastFitToken = fitToken
            fitInView()
        }
        if actualToken != lastActualToken {
            lastActualToken = actualToken
            resetToActualSize()
        }
    }

    func fitInView() {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 16, bounds.height > 16 else {
            return
        }
        followsWindowSize = true
        let padding: CGFloat = 16
        let availW = max(1, bounds.width - padding * 2)
        let availH = max(1, bounds.height - padding * 2)
        let nextScale = min(availW / imageSize.width, availH / imageSize.height)
        scale = max(0.05, min(20.0, nextScale))
        offset = CGPoint(
            x: (bounds.width - imageSize.width * scale) / 2.0,
            y: (bounds.height - imageSize.height * scale) / 2.0
        )
        hasInitializedFit = true
        onZoomChanged(Double(scale))
        needsDisplay = true
    }

    func resetToActualSize() {
        guard imageSize.width > 0, imageSize.height > 0 else { return }
        followsWindowSize = false
        scale = 1.0
        offset = CGPoint(
            x: (bounds.width - imageSize.width) / 2.0,
            y: (bounds.height - imageSize.height) / 2.0
        )
        hasInitializedFit = true
        onZoomChanged(1.0)
        needsDisplay = true
    }

    // Keep one texture for the rendered map. Sidebar animations, zoom and
    // selection only update layer geometry, never rasterize the PNG again.
    override func updateLayer() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if paper.superlayer !== layer {
            layer.addSublayer(paper)
            layer.addSublayer(selection)
        }
        layer.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer.masksToBounds = true
        paper.isHidden = cgImage == nil
        if (paper.contents as AnyObject?) !== cgImage {
            paper.contents = cgImage
        }
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        if size != paper.bounds.size {
            paper.bounds = CGRect(origin: .zero, size: size)
            paper.shadowPath = CGPath(rect: paper.bounds, transform: nil)
        }
        paper.position = CGPoint(x: offset.x + size.width / 2, y: offset.y + size.height / 2)

        let rect = currentSelectionRect()
        selection.isHidden = !isBoxSelecting || rect.width < 2 || rect.height < 2
        if !selection.isHidden {
            selection.frame = rect
            let accent = boxSelectionExact ? NSColor.systemOrange : NSColor.controlAccentColor
            selection.backgroundColor = accent.withAlphaComponent(boxSelectionExact ? 0.14 : 0.18).cgColor
            selection.borderColor = accent.withAlphaComponent(0.9).cgColor
        }
    }

    private func currentSelectionRect() -> CGRect {
        CGRect(
            x: min(boxStartPoint.x, boxCurrentPoint.x),
            y: min(boxStartPoint.y, boxCurrentPoint.y),
            width: abs(boxCurrentPoint.x - boxStartPoint.x),
            height: abs(boxCurrentPoint.y - boxStartPoint.y)
        )
    }

    private func zoom(by factor: CGFloat, anchor: CGPoint) {
        onHoverCoordinate(nil)
        guard imageSize.width > 0 else { return }
        let clampedScale = max(0.05, min(64.0, scale * factor))
        let effectiveFactor = clampedScale / scale
        guard abs(effectiveFactor - 1.0) > 1e-6 else { return }
        followsWindowSize = false
        offset.x = anchor.x - (anchor.x - offset.x) * effectiveFactor
        offset.y = anchor.y - (anchor.y - offset.y) * effectiveFactor
        scale = clampedScale
        onZoomChanged(Double(scale))
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        let anchor = convert(event.locationInWindow, from: nil)
        let factor = max(0.5, min(2.0, 1.0 + event.magnification))
        zoom(by: factor, anchor: anchor)
    }

    override func scrollWheel(with event: NSEvent) {
        onHoverCoordinate(nil)
        guard cgImage != nil else { return }
        if event.hasPreciseScrollingDeltas && !event.modifierFlags.contains(.command) {
            followsWindowSize = false
            offset.x += event.scrollingDeltaX
            offset.y += event.scrollingDeltaY
            needsDisplay = true
        } else {
            let rawDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.25 : event.scrollingDeltaY * 3.0
            let factor = pow(2.0, rawDelta / 120.0)
            let anchor = convert(event.locationInWindow, from: nil)
            zoom(by: CGFloat(factor), anchor: anchor)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        onHoverCoordinate(nil)
    }

    override func mouseDown(with event: NSEvent) {
        onHoverCoordinate(nil)
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        let isShift = event.modifierFlags.contains(.shift)
        let isOption = event.modifierFlags.contains(.option)
        let isCommand = event.modifierFlags.contains(.command)
        let shouldBoxSelect = (interactionMode == .select || isShift || isCommand) && cgImage != nil

        if shouldBoxSelect {
            isBoxSelecting = true
            boxStartPoint = pt
            boxCurrentPoint = pt
            boxSelectionForceNewWorkspace = isCommand
            boxSelectionExact = isOption
            needsDisplay = true
            return
        }

        if event.clickCount == 2 && cgImage != nil {
            fitInView()
            return
        }

        isDraggingPan = true
        lastPanPoint = pt
        window?.invalidateCursorRects(for: self)
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if isBoxSelecting {
            boxCurrentPoint = pt
            boxSelectionForceNewWorkspace = event.modifierFlags.contains(.command)
            boxSelectionExact = event.modifierFlags.contains(.option)
            needsDisplay = true
            return
        }
        if isDraggingPan {
            followsWindowSize = false
            offset.x += pt.x - lastPanPoint.x
            offset.y += pt.y - lastPanPoint.y
            lastPanPoint = pt
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if isBoxSelecting {
            boxCurrentPoint = pt
            boxSelectionForceNewWorkspace = event.modifierFlags.contains(.command)
            boxSelectionExact = event.modifierFlags.contains(.option)
            let rect = currentSelectionRect()
            isBoxSelecting = false
            needsDisplay = true

            if rect.width >= 12, rect.height >= 12, let bbox = mapBbox, bbox.count == 4 {
                let left = bbox[0], top = bbox[1], right = bbox[2], bottom = bbox[3]
                let px1 = Double((rect.minX - offset.x) / scale)
                let py1 = Double((rect.minY - offset.y) / scale)
                let px2 = Double((rect.maxX - offset.x) / scale)
                let py2 = Double((rect.maxY - offset.y) / scale)

                let cx1 = max(left, min(right, px1))
                let cy1 = max(top, min(bottom, py1))
                let cx2 = max(left, min(right, px2))
                let cy2 = max(top, min(bottom, py2))

                let frameW = max(1.0, right - left)
                let frameH = max(1.0, bottom - top)

                let u0 = (cx1 - left) / frameW
                let u1 = (cx2 - left) / frameW
                let v1 = 1.0 - (cy1 - top) / frameH
                let v0 = 1.0 - (cy2 - top) / frameH
                if u1 > u0, v1 > v0 {
                    onBoxSelected(u0, v0, u1, v1, boxSelectionForceNewWorkspace, boxSelectionExact)
                }
            }
            return
        }
        if isDraggingPan {
            isDraggingPan = false
            window?.invalidateCursorRects(for: self)
        }
    }

    private func updateHover(at point: CGPoint) {
        guard let hoverGrid, let bbox = mapBbox, bbox.count == 4, scale > 0 else {
            onHoverCoordinate(nil)
            return
        }
        let px = Double((point.x - offset.x) / scale)
        let py = Double((point.y - offset.y) / scale)
        let left = bbox[0], top = bbox[1], right = bbox[2], bottom = bbox[3]
        guard px >= left, px <= right, py >= top, py <= bottom else {
            onHoverCoordinate(nil)
            return
        }
        let u = (px - left) / max(1.0, right - left)
        let v = 1.0 - (py - top) / max(1.0, bottom - top)
        guard let center = hoverGrid.coordinate(u: u, v: v) else {
            onHoverCoordinate(nil)
            return
        }
        // Convert a six-point hit radius to local units for sparse tracks.
        let du = 6 / max(1, scale * (right - left))
        let dv = 6 / max(1, scale * (bottom - top))
        let a = hoverGrid.coordinate(u: u + (u > 0.5 ? -du : du), v: v) ?? center
        let b = hoverGrid.coordinate(u: u, v: v + (v > 0.5 ? -dv : dv)) ?? center
        onHoverCoordinate(HoverPosition(
            lon: center.lon, lat: center.lat,
            toleranceX: hypot(a.lon - center.lon, b.lon - center.lon),
            toleranceY: hypot(a.lat - center.lat, b.lat - center.lat)
        ))
    }
}
