import SwiftUI
import Foundation
import XCTest
@testable import Graticule

final class GraticuleTests: XCTestCase {
    func testHoverGridDecodeAndBilinearInterpolation() {
        // 2x2 grid:
        // j=0 (v=0): (10, -20), (20, -20)
        // j=1 (v=1): (10, 0),   (20, 0)
        let floats: [Float] = [
            10, -20, 20, -20,
            10,   0, 20,   0
        ]
        var data = Data()
        for val in floats {
            var le = val.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        let b64 = data.base64EncodedString()
        guard let grid = HoverGrid(base64: b64, size: 2) else {
            XCTFail("Expected HoverGrid to decode")
            return
        }

        let center = grid.coordinate(u: 0.5, v: 0.5)
        XCTAssertNotNil(center)
        XCTAssertEqual(center!.lon, 15.0, accuracy: 1e-4)
        XCTAssertEqual(center!.lat, -10.0, accuracy: 1e-4)

        let topRight = grid.coordinate(u: 1.0, v: 1.0)
        XCTAssertNotNil(topRight)
        XCTAssertEqual(topRight!.lon, 20.0, accuracy: 1e-4)
        XCTAssertEqual(topRight!.lat, 0.0, accuracy: 1e-4)

        XCTAssertNil(grid.coordinate(u: -0.1, v: 0.5))
    }

    func testHoverGridRejectsDatelineJumpAndNaN() {
        let floats: [Float] = [
            175, 10, -175, 10,
            175, 20, -175, 20
        ]
        var data = Data()
        for val in floats {
            var le = val.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        let grid = HoverGrid(base64: data.base64EncodedString(), size: 2)!
        XCTAssertNil(grid.coordinate(u: 0.5, v: 0.5))

        let nanFloats: [Float] = [
            Float.nan, 0, 10, 0,
            0, 10, 10, 10
        ]
        var nanData = Data()
        for val in nanFloats {
            var le = val.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { nanData.append(contentsOf: $0) }
        }
        let nanGrid = HoverGrid(base64: nanData.base64EncodedString(), size: 2)!
        XCTAssertNil(nanGrid.coordinate(u: 0.5, v: 0.5))
    }

    func testRegionHistoryStackLifecycle() {
        var stack = RegionHistoryStack()
        XCTAssertFalse(stack.isDrilledDown)

        let root = RegionEntry(label: "Full Grid", region: [0, 360, -90, 90], projection: "Q16c", projectionMode: "auto", title: "Root")
        stack.reset(root: root)
        XCTAssertFalse(stack.isDrilledDown)
        XCTAssertFalse(stack.canGoBack)
        XCTAssertFalse(stack.canGoForward)

        let sub1 = RegionEntry(label: "Pacific", region: [110, 250, -30, 50], projection: "M16c", projectionMode: "auto", title: "Pacific")
        let sub2 = RegionEntry(label: "SCS", region: [105, 125, 0, 25], projection: "M16c", projectionMode: "auto", title: "SCS")
        stack.push(sub1)
        stack.push(sub2)

        XCTAssertTrue(stack.isDrilledDown)
        XCTAssertEqual(stack.current?.label, "SCS")
        XCTAssertTrue(stack.canGoBack)
        XCTAssertFalse(stack.canGoForward)

        XCTAssertEqual(stack.goBack()?.label, "Pacific")
        XCTAssertTrue(stack.canGoForward)
        XCTAssertEqual(stack.goForward()?.label, "SCS")
        XCTAssertEqual(stack.jump(to: 0)?.label, "Full Grid")

        // Pushing after going back truncates forward branch
        let alt = RegionEntry(label: "Atlantic", region: [-70, 0, 0, 50], projection: "M16c", projectionMode: "auto", title: "Atlantic")
        stack.push(alt)
        XCTAssertEqual(stack.entries.map(\.label), ["Full Grid", "Atlantic"])
        XCTAssertFalse(stack.canGoForward)

        // Clean region labels omit trailing .0 and use spaced en-dash (Style 1)
        XCTAssertEqual(RegionEntry.formatRegionLabel([112.0, 135.0, 18.0, 40.0], isGeographic: true), "112° – 135°, 18° – 40°")
        XCTAssertEqual(RegionEntry.formatRegionLabel([112.5, 134.25, 18.0, 39.5], isGeographic: true), "112.5° – 134.25°, 18° – 39.5°")
        XCTAssertEqual(RegionEntry.formatRegionLabel([0.0, 10.0, -5.5, 20.0], isGeographic: false), "X 0 – 10, Y -5.5 – 20")

        // Backward-compatible decoding of legacy SSHProfile JSON
        let legacyJSON = Data(#"{"host":"example","rootPath":"/data","pythonPath":"/bin/python3","computePrefix":""}"#.utf8)
        let decoded = try? JSONDecoder().decode(SSHProfile.self, from: legacyJSON)
        XCTAssertEqual(decoded?.host, "example")
        XCTAssertEqual(decoded?.gmtPath, "")
        XCTAssertEqual(decoded?.remoteInit, "")
        XCTAssertEqual(decoded?.slurmPartition, "")
        XCTAssertEqual(decoded?.slurmThresholdGB, "")

        // Release note decoding for What's New dialog
        let noteJSON = Data(#"{"version":"0.9.0","date":"2026-12-21","title":"Update","highlights":["Feature A"]}"#.utf8)
        let note = try? JSONDecoder().decode(ReleaseNoteEntry.self, from: noteJSON)
        XCTAssertEqual(note?.version, "0.9.0")
        XCTAssertEqual(note?.highlights, ["Feature A"])
    }

    @MainActor
    func testPreviewQueueOnlyRunsLatestPendingJob() async {
        let q = PreviewQueue()
        var sequence = [Int]()
        await q.submit {
            sequence.append(1)
            await q.submit { sequence.append(2) }
            await q.submit { sequence.append(3) }
            sequence.append(4)
        }
        XCTAssertEqual(sequence, [1, 4, 3])
        await q.submit {
            await q.submit { sequence.append(5) }
            q.discardPending()
        }
        XCTAssertEqual(sequence, [1, 4, 3])
    }

    func testCanvasKeepsFrameForStyleAndSliceChanges() {
        var config = PlotConfig()
        config.region = [10, 12, 20, 25]
        let initial = CanvasGeometry(config)
        config.title = "Wind"
        config.cpt = "haxby"
        config.sliceIndices = ["time": 1]
        XCTAssertEqual(CanvasGeometry(config), initial)
        config.region = [10, 11, 20, 21]
        XCTAssertNotEqual(CanvasGeometry(config), initial)
        config.region = initial.region
        config.projection = "M16c"
        XCTAssertNotEqual(CanvasGeometry(config), initial)
    }

    func testRangeModeOnlyPinsManualValues() {
        var cfg = PlotConfig()
        cfg.setRangeMode(.manual, displayedRange: [-1, 3])
        XCTAssertEqual(cfg.rangeMode, .manual)
        XCTAssertEqual(cfg.cptRange, [-1, 3])
        cfg.setRangeMode(.symmetric, displayedRange: [-1, 3])
        XCTAssertNil(cfg.cptRange)
        XCTAssertTrue(cfg.symmetricCpt)
        cfg.setRangeMode(.automatic, displayedRange: [-3, 3])
        XCTAssertNil(cfg.cptRange)
        XCTAssertFalse(cfg.symmetricCpt)
    }

    func testPlotConfigJSONRoundTrip() throws {
        var cfg = PlotConfig()
        cfg.sourcePath = "/tmp/sample.nc"
        cfg.variableName = "temp"
        cfg.region = [100, 130, 20, 40]
        cfg.cptRange = [-5, 35]
        cfg.sliceIndices = ["time": 2, "depth": 1]
        cfg.cpt = "vik"
        cfg.borderMode = "cn_la"
        cfg.borderPen = "0.6p,red"
        cfg.cnBorderDir = "/tmp/cn"

        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(PlotConfig.self, from: data)
        XCTAssertEqual(decoded, cfg)
    }

    @MainActor
    func testDefaultDatasetOpenBehaviorIsSmart() {
        UserDefaults.standard.removeObject(forKey: "Graticule.datasetOpenBehavior")
        UserDefaults.standard.removeObject(forKey: "Graticule.enableCNBorders")
        let env = BackendEnvironment()
        XCTAssertEqual(env.datasetOpenBehavior, .smart)
        XCTAssertFalse(env.enableCNBorders)
    }

    func testLiveRPCServerIntegration() async throws {
        let python = BackendEnvironment.detectPythonPath()
        let gmt = BackendEnvironment.detectGMTPath(pythonPath: python)
        let root = BackendEnvironment.detectSourceRoot()

        try XCTSkipUnless(
            python != nil && gmt != nil && root != nil,
            "Missing runtime: python=\(python ?? "nil") gmt=\(gmt ?? "nil") root=\(root ?? "nil")"
        )

        let tempNC = FileManager.default.temporaryDirectory
            .appendingPathComponent("swift_rpc_test_\(UUID().uuidString).nc")
        defer { try? FileManager.default.removeItem(at: tempNC) }

        // Create tiny sample NetCDF via Python xarray/numpy
        let createProc = Process()
        createProc.executableURL = URL(fileURLWithPath: python!)
        createProc.arguments = [
            "-B", "-c",
            """
            import numpy as np, xarray as xr
            lon = np.linspace(100, 130, 13)
            lat = np.linspace(10, 40, 13)
            val = np.sin(np.deg2rad(lat[:, None])) * np.cos(np.deg2rad(lon[None, :]))
            xr.Dataset({'sst': (('lat', 'lon'), val, {'units': 'degC'})}, coords={'lon': lon, 'lat': lat}).to_netcdf(r'\(tempNC.path)')
            """
        ]
        try createProc.run()
        createProc.waitUntilExit()
        XCTAssertEqual(createProc.terminationStatus, 0)

        let client = RPCClient()
        await client.configure(pythonPath: python, gmtPath: gmt, sourceRoot: root)

        let info = try await client.ping()
        XCTAssertEqual(info.version, "0.9.0")
        XCTAssertFalse(info.gmtVersion.isEmpty)

        let ds = try await client.openDataset(path: tempNC.path)
        XCTAssertEqual(ds.plotableVariables.first?.name, "sst")

        let variable = ds.plotableVariables[0]
        let cfg = PlotConfig.defaultConfig(for: variable, dataset: ds, previewLOD: true, previewDPI: 90)
        let render = try await client.render(config: cfg, includeHover: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: render.imagePath))
        XCTAssertEqual(render.hoverGridSize, 65)
        let peek = try await client.sampleValue(
            at: HoverPosition(lon: 115, lat: 25, toleranceX: 0, toleranceY: 0), config: render.resolvedConfig)
        XCTAssertEqual(try XCTUnwrap(peek), sin(25 * Double.pi / 180) * cos(115 * Double.pi / 180), accuracy: 1e-6)

        let hover = HoverGrid(base64: render.hoverB64, size: render.hoverGridSize)
        XCTAssertNotNil(hover)
        let mid = hover?.coordinate(u: 0.5, v: 0.5)
        XCTAssertNotNil(mid)
        XCTAssertEqual(mid!.lon, 115.0, accuracy: 2.0)
        XCTAssertEqual(mid!.lat, 25.0, accuracy: 2.0)

        await client.shutdown()
    }

    @MainActor
    func testTrackDropPreservesPlotUntilVariableSelection() async throws {
        let workspace = WorkspaceManager.shared
        guard let python = workspace.environment.resolvedPythonPath else {
            throw XCTSkip("Python is unavailable")
        }
        try XCTSkipUnless(workspace.environment.resolvedGMTPath != nil && workspace.environment.resolvedSourceRoot != nil,
                          "Live backend unavailable")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("track_\(UUID()).nc")
        defer { try? FileManager.default.removeItem(at: file) }
        let create = Process()
        create.executableURL = URL(fileURLWithPath: python)
        create.arguments = ["-B", "-c", """
            import sys, xarray as xr
            xr.Dataset({'lon': ('time', [359., 0., 1.]), 'lat': ('time', [-2., 0., 2.]),
                        'value': ('time', [1., 2., 3.])}).to_netcdf(sys.argv[1])
            """, file.path]
        try create.run()
        create.waitUntilExit()
        XCTAssertEqual(create.terminationStatus, 0)

        let id = workspace.createOrClaimInitialSessionID()
        let session = workspace.session(for: id)
        defer {
            workspace.unregisterSession(id: id)
            workspace.datasets.removeAll()
        }
        session.datasetPath = "/original.nc"
        session.variableName = "sst"
        session.config = PlotConfig(sourcePath: "/original.nc", variableName: "sst")
        session.inspectedTarget = .variable(datasetPath: "/original.nc", variableName: "sst")
        session.readout.zoomScale = 2
        let original = session.config
        await workspace.openFiles([file, file], preferredSessionID: id, isDrop: true)
        XCTAssertEqual(workspace.sessionOrder, [id])
        XCTAssertEqual(session.config, original)
        XCTAssertEqual(session.inspectedTarget, .variable(datasetPath: "/original.nc", variableName: "sst"))
        XCTAssertEqual(session.readout.zoomScale, 2)
        XCTAssertEqual(workspace.datasets.count, 1)
        let dataset = try XCTUnwrap(workspace.datasets.first, session.errorMessage ?? "")
        XCTAssertEqual(dataset.plotableVariables.map(\.name), ["value"])
        XCTAssertTrue(dataset.plotableVariables.first?.isTrack == true)
        XCTAssertTrue(GMTColorPalettes.builtInNames.contains("haxby"))

        await workspace.selectVariable(datasetPath: dataset.filePath, varName: "value", inSession: id, openInNewWorkspace: false)
        XCTAssertEqual(session.config?.sliceIndices, [:])
        XCTAssertEqual(session.currentRender?.resolvedConfig.cptRange, [1, 3], session.errorMessage ?? "")
        let result = try XCTUnwrap(session.currentRender)
        let sample = try await workspace.rpc.sampleValue(
            at: HoverPosition(lon: -1, lat: -2, toleranceX: 0.1, toleranceY: 0.1),
            config: result.resolvedConfig
        )
        XCTAssertEqual(sample, 1)
        let canvas = MapCanvasNSView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        var zoom = 0.0
        canvas.onZoomChanged = { zoom = $0 }
        let frame = CanvasGeometry(result.resolvedConfig)
        canvas.updateImage(path: result.imagePath, geometry: frame, bbox: [10, 20, 210, 220])
        canvas.resetToActualSize()
        let second = file.deletingPathExtension().appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: second) }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: result.imagePath), to: second)
        canvas.updateImage(path: second.path, geometry: frame, bbox: [20, 30, 420, 430])
        XCTAssertEqual(zoom, 0.5, accuracy: 1e-6)
        canvas.setFrameSize(NSSize(width: 300, height: 200))
        XCTAssertEqual(zoom, 0.5, accuracy: 1e-6, "Manual zoom survives window resizing")
        canvas.fitInView()
        let smallZoom = zoom
        canvas.setFrameSize(NSSize(width: 600, height: 400))
        XCTAssertGreaterThan(zoom, smallZoom, "Fit mode follows the canvas size")
        XCTAssertEqual(workspace.sessionOrder, [id])
        await workspace.rpc.shutdown()
    }

    @MainActor
    func testCanvasReusesImageDuringResizeAndBoxSelection() throws {
        _ = NSApplication.shared
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 100, pixelsHigh: 100,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)

        let rect = CGRect(x: 0, y: 0, width: 232, height: 232)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let canvas = MapCanvasNSView(frame: rect)
        window.contentView?.addSubview(canvas)
        let geometry = CanvasGeometry(PlotConfig())
        canvas.updateImage(path: url.path, geometry: geometry, bbox: [0, 0, 100, 100])
        canvas.updateLayer()
        let paper = try XCTUnwrap(canvas.layer?.sublayers?.first { $0.contents != nil })
        let image = try XCTUnwrap(paper.contents as AnyObject?)
        for width in [132, 182, 232] {
            canvas.setFrameSize(CGSize(width: width, height: 232))
            canvas.updateLayer()
            XCTAssertTrue((paper.contents as AnyObject?) === image)
            XCTAssertEqual(paper.frame.width, CGFloat(width - 32), accuracy: 0.01)
        }

        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(NSPoint(x: x, y: y), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
        }
        var box: [Double] = []
        canvas.onBoxSelected = { x0, y0, x1, y1, _, _ in box = [x0, y0, x1, y1] }
        canvas.setInteractionMode(.select)
        canvas.mouseDown(with: try mouse(.leftMouseDown, 66, 66))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 166, 116))
        canvas.updateLayer()
        let overlay = try XCTUnwrap(canvas.layer?.sublayers?.first { $0.borderWidth > 0 })
        XCTAssertFalse(overlay.isHidden)
        XCTAssertEqual(overlay.frame, CGRect(x: 66, y: 66, width: 100, height: 50))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 166, 116))
        canvas.updateLayer()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(box, [0.25, 0.5, 0.75, 0.75])
        XCTAssertTrue((paper.contents as AnyObject?) === image)
        canvas.updateImage(path: nil, geometry: geometry, bbox: nil)
        canvas.updateLayer()
        XCTAssertNil(paper.contents)
    }

    func testProjectionCenterMeridianAndCartesianLabels() {
        XCTAssertTrue(ProjectionCenterHelper.supportsCentralMeridian("R0/16c"))
        XCTAssertTrue(ProjectionCenterHelper.supportsCentralMeridian("Q16c"))
        XCTAssertFalse(ProjectionCenterHelper.supportsCentralMeridian("X16c/10c"))
        XCTAssertFalse(ProjectionCenterHelper.supportsCentralMeridian("IntMollOcean"))

        XCTAssertEqual(ProjectionCenterHelper.extractCentralMeridian(from: "W0/16c"), 0.0)
        XCTAssertEqual(ProjectionCenterHelper.extractCentralMeridian(from: "S180/90/15c"), 180.0)
        XCTAssertNil(ProjectionCenterHelper.extractCentralMeridian(from: "Q16c"))

        XCTAssertEqual(ProjectionCenterHelper.applyingCentralMeridian(180.0, to: "R0/16c"), "R180/16c")
        XCTAssertEqual(ProjectionCenterHelper.applyingCentralMeridian(180.0, to: "Q16c"), "Q180/16c")
        XCTAssertEqual(ProjectionCenterHelper.applyingCentralMeridian(0.0, to: "Kf180/16c"), "Kf0/16c")
        XCTAssertEqual(ProjectionCenterHelper.applyingCentralMeridian(180.0, to: "S0/90/15c"), "S180/90/15c")

        let shifted = ProjectionCenterHelper.shiftedGlobalRegion([-180.0, 180.0, -90.0, 90.0], lon0: 180.0)
        XCTAssertEqual(shifted, [0.0, 360.0, -90.0, 90.0])

        XCTAssertEqual(
            RegionEntry.formatRegionLabel([0.0, 1415.0, 0.0, 959.0], isGeographic: false),
            "X 0 – 1415, Y 0 – 959"
        )
        XCTAssertTrue(GMTColorPalettes.builtInNames.contains("panoply"))
        XCTAssertTrue(GMTColorPalettes.builtInNames.contains("categorical"))
        XCTAssertFalse(GMTColorPalettes.builtInNames.contains("coolwarm"))
    }

    func testInspectTargetCDLSummaryAndDimensionlessColorbarTitle() throws {
        let json = """
        {
          "file_path": "/tmp/tid.nc",
          "file_name": "tid.nc",
          "dimensions": {"lat": 10, "lon": 20},
          "dimension_coords": {},
          "global_attrs": [["title", "Sample TID"]],
          "variables": [
            {
              "name": "tid",
              "display_title": "Type Identifier",
              "dimensions": ["lat", "lon"],
              "shape": [10, 20],
              "dtype": "int8",
              "attrs": [["units", "1"], ["long_name", "Type Identifier"]],
              "is_2d_plotable": true,
              "x_dim": "lon",
              "y_dim": "lat",
              "slice_dims": [],
              "is_geographic": true,
              "unsupported_reason": "",
              "x_range": [-180.0, 180.0],
              "y_range": [-90.0, 90.0],
              "v_range": [0.0, 70.0],
              "flag_values": [0.0, 10.0],
              "flag_meanings": ["Land", "Singlebeam"],
              "is_categorical": true,
              "default_cpt": "categorical",
              "default_symmetric": false
            }
          ]
        }
        """
        let ds = try JSONDecoder().decode(DatasetMeta.self, from: Data(json.utf8))
        let cfg = PlotConfig.defaultConfig(for: ds.variables[0], dataset: ds, previewLOD: true, previewDPI: 90)
        XCTAssertEqual(cfg.colorbarTitle, "")

        var old = cfg
        old.cpt = "haxby"
        old.title = "Previous pass"
        old.region = [1, 2, 3, 4]
        old.cptRange = [0, 20]
        var next = cfg
        next.sourcePath = "/tmp/other.nc"
        next.inheritStyle(from: old, previous: ds.variables[0], next: ds.variables[0])
        XCTAssertEqual(next.cpt, old.cpt)
        XCTAssertEqual(next.cptRange, old.cptRange)
        XCTAssertEqual(next.region, cfg.region)
        XCTAssertEqual(next.title, cfg.title)

        let cdl = ds.cdlSummary()
        XCTAssertTrue(cdl.contains("netcdf tid {"))
        XCTAssertTrue(cdl.contains("lat = 10 ;"))
        XCTAssertTrue(cdl.contains("int8 tid(lat, lon) ;"))
        XCTAssertTrue(cdl.contains("tid:units = \"1\" ;"))
        XCTAssertTrue(cdl.contains(":title = \"Sample TID\" ;"))

        let target = InspectTarget.variable(datasetPath: "/tmp/tid.nc", variableName: "tid")
        XCTAssertEqual(target.datasetPath, "/tmp/tid.nc")
        XCTAssertEqual(target.variableName, "tid")
        XCTAssertNil(target.isPlotableGroup)

        let groupTarget = InspectTarget.group(datasetPath: "/tmp/tid.nc", isPlotable: true)
        XCTAssertEqual(groupTarget.datasetPath, "/tmp/tid.nc")
        XCTAssertNil(groupTarget.variableName)
        XCTAssertEqual(groupTarget.isPlotableGroup, true)
    }

    @MainActor
    func testSidebarSelectionAndCloseShortcut() async throws {
        _ = NSApplication.shared
        let workspace = WorkspaceManager.shared
        let id = workspace.createOrClaimInitialSessionID()
        let session = workspace.session(for: id)
        defer {
            workspace.unregisterSession(id: id)
            workspace.datasets.removeAll()
        }
        let tracks = try ["ka", "ku"].map { group in
            let json = """
            {"name":"\(group)/alt","display_title":"Altitude","dimensions":["\(group)/time"],
             "shape":[3],"dtype":"float64","attrs":[],"is_2d_plotable":false,"is_track":true,
             "slice_dims":[],"is_geographic":true,"unsupported_reason":"","default_cpt":"turbo","default_symmetric":false}
            """
            return try JSONDecoder().decode(VarMeta.self, from: Data(json.utf8))
        }
        XCTAssertEqual(tracks.map(\.shortName), ["alt", "alt"])
        workspace.datasets = ["a", "b", "c"].map {
            DatasetMeta(filePath: "/\($0).nc", fileName: "\($0).nc",
                        dimensions: [:], dimensionCoords: [:], globalAttrs: [], variables: $0 == "a" ? tracks : [])
        }
        session.datasetPath = "/b.nc"
        session.config = PlotConfig(sourcePath: "/b.nc")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 450),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: DatasetSidebarView(workspace: workspace, session: session))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(findView(NSOutlineView.self, in: host))
        XCTAssertTrue(table.allowsMultipleSelection)
        // a, ka, ku, b, c. Both groups start collapsed.
        XCTAssertEqual(table.numberOfRows, 5)
        table.selectRowIndexes([2], byExtendingSelection: false)
        await Task.yield()
        XCTAssertEqual(session.inspectedTarget?.groupPath, "ku")
        table.expandItem(table.item(atRow: 2))
        XCTAssertEqual(table.numberOfRows, 6)
        table.selectRowIndexes(IndexSet(0...3), byExtendingSelection: false)
        table.selectRowIndexes([5], byExtendingSelection: true)
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.selectedRowIndexes, [0, 1, 2, 3, 5])
        let delete = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}",
            isARepeat: false, keyCode: 51))
        window.makeFirstResponder(nil)
        XCTAssertFalse(table.performKeyEquivalent(with: delete))
        XCTAssertEqual(workspace.datasets.count, 3)
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertTrue(window.performKeyEquivalent(with: delete))
        XCTAssertEqual(workspace.datasets.map(\.filePath), ["/b.nc"])
        XCTAssertEqual(session.config?.sourcePath, "/b.nc")
        workspace.closeDatasets(paths: ["/b.nc"])
        XCTAssertNil(session.config)
        XCTAssertEqual(session.selectedInspectorTab, .info)
    }

    @MainActor
    func testWorkspaceToolbarFollowsLastChoiceAcrossTabsAndLaunches() throws {
        _ = NSApplication.shared
        let suite = "GraticuleTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = NSToolbar(identifier: "first")
        let second = NSToolbar(identifier: "second")
        let a = WorkspaceToolbarPreference(defaults: defaults)
        let b = WorkspaceToolbarPreference(defaults: defaults)
        a.attach(to: first)
        XCTAssertEqual(first.displayMode, .iconAndLabel)
        let menu = LegacyToolbarMenu(toolbar: first)
        XCTAssertEqual(menu.menu.items.first?.state, .on)
        menu.menu.performActionForItem(at: 1)
        XCTAssertEqual(first.displayMode, .iconOnly)
        b.attach(to: second)
        XCTAssertEqual(second.displayMode, .iconOnly)

        second.displayMode = .iconAndLabel
        // Closing a tab group can reapply an inactive tab's existing value.
        first.displayMode = .iconOnly
        a.restore(on: first)
        XCTAssertEqual(first.displayMode, .iconAndLabel)
        first.displayMode = .iconOnly
        let restored = NSToolbar(identifier: "reopened")
        let next = WorkspaceToolbarPreference(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        next.attach(to: restored)
        XCTAssertEqual(restored.displayMode, .iconOnly)
    }

    @MainActor
    func testLegacyToolbarMenuExcludesWindowControls() throws {
        _ = NSApplication.shared
        let toolbar = NSToolbar(identifier: "test")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.toolbar = toolbar
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let button = close.convert(close.bounds, to: nil)
        XCTAssertFalse(LegacyToolbarMenu.isToolbarPoint(.init(x: button.midX, y: button.midY), in: window))
        XCTAssertFalse(LegacyToolbarMenu.isToolbarPoint(.init(x: 500, y: 350), in: window))
        XCTAssertTrue(LegacyToolbarMenu.isToolbarPoint(.init(x: 500, y: button.midY), in: window))
    }

    @MainActor
    func testIndependentWorkspacesUseDistinctSwiftUIScenes() {
        _ = NSApplication.shared
        let workspace = WorkspaceManager.shared
        let previous = workspace.openWindowHandler
        var opened: [UUID] = []
        workspace.openWindowHandler = { opened.append($0) }
        let parent = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        parent.tabbingIdentifier = workspace.tabbingIdentifier
        let first = workspace.openWorkspace(.window, from: parent)
        let second = workspace.openWorkspace(.window, from: parent)
        defer {
            workspace.unregisterSession(id: first.id)
            workspace.unregisterSession(id: second.id)
            workspace.openWindowHandler = previous
        }
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(opened, [first.id, second.id])
        XCTAssertTrue(workspace.session(for: first.id) === first)
        XCTAssertEqual(workspace.activeSessionID, second.id)
        XCTAssertNil(parent.tabbedWindows)
        XCTAssertEqual(WorkspaceDestination.window.openTitle, "Open in New Window")
        XCTAssertEqual(WorkspaceDestination.tab.openTitle, "Open in New Tab")
        if #available(macOS 14.0, *) {
            XCTAssertEqual(WorkspaceDestination.preferred, .tab)
        } else {
            XCTAssertEqual(WorkspaceDestination.preferred, .window)
        }
    }

    @MainActor
    func testWorkspaceTabIsPreparedOffscreen() throws {
        guard #available(macOS 14.0, *) else { throw XCTSkip("Ventura uses independent windows") }
        _ = NSApplication.shared
        let workspace = WorkspaceManager.shared
        let session = workspace.session(for: UUID())
        defer { workspace.unregisterSession(id: session.id) }
        let parent = NSWindow(contentRect: NSRect(x: 80, y: 100, width: 1100, height: 700),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        parent.tabbingIdentifier = workspace.tabbingIdentifier
        let child = WorkspaceWindowView.makeTab(for: session, in: workspace, parent: parent)
        defer { child.contentViewController = nil }
        XCTAssertFalse(child.isVisible)
        XCTAssertTrue(session.window === child)
        XCTAssertEqual(child.tabbingIdentifier, parent.tabbingIdentifier)
        XCTAssertEqual(child.tabbingMode, .preferred)
        XCTAssertEqual(child.frame.width, parent.frame.width, accuracy: 0.5)
        child.contentView?.layoutSubtreeIfNeeded()
        let toolbar = try XCTUnwrap(child.toolbar)
        let items = toolbar.items.map(\.itemIdentifier)
        XCTAssertEqual(Array(items.suffix(4)), [.flexibleSpace, .init("script"), .init("export"), .init("inspector")])
        XCTAssertTrue(toolbar.centeredItemIdentifiers.contains(.init("render")))
        XCTAssertTrue(toolbar.centeredItemIdentifiers.isDisjoint(with: items.suffix(3)))
        if #unavailable(macOS 26.0) {
            XCTAssertEqual(child.toolbarStyle, .expanded)
        }
    }

    @MainActor
    func testWorkspaceToolbarNamesCanBeReusedAfterClose() throws {
        let first = WorkspaceToolbarPreference()
        var second: WorkspaceToolbarPreference? = WorkspaceToolbarPreference()
        let secondID = try XCTUnwrap(second?.identifier)
        XCTAssertNotEqual(first.identifier, secondID)
        second = nil
        let replacement = WorkspaceToolbarPreference()
        XCTAssertEqual(replacement.identifier, secondID)
        XCTAssertNotEqual(first.identifier, replacement.identifier)
    }

    @MainActor
    func testWorkspaceToolbarsDoNotMirrorItemChanges() throws {
        guard #available(macOS 14.0, *) else { throw XCTSkip("Ventura uses independent windows") }
        _ = NSApplication.shared
        let workspace = WorkspaceManager.shared
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 740),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        parent.tabbingIdentifier = workspace.tabbingIdentifier
        let sessions = [workspace.session(for: UUID()), workspace.session(for: UUID())]
        let tabs = sessions.map { WorkspaceWindowView.makeTab(for: $0, in: workspace, parent: parent) }
        defer {
            for tab in tabs { tab.contentViewController = nil }
            for session in sessions { workspace.unregisterSession(id: session.id) }
        }
        for tab in tabs { tab.contentView?.layoutSubtreeIfNeeded() }
        let first = try XCTUnwrap(tabs[0].toolbar)
        let second = try XCTUnwrap(tabs[1].toolbar)
        XCTAssertNotEqual(first.identifier, second.identifier)

        // A layout change in one tab must never mutate an existing sibling.
        let original = first.items.map(\.itemIdentifier)
        let index = try XCTUnwrap(second.items.firstIndex { $0.itemIdentifier.rawValue == "script" })
        second.removeItem(at: index)
        XCTAssertFalse(second.items.contains { $0.itemIdentifier.rawValue == "script" })
        XCTAssertEqual(first.items.map(\.itemIdentifier), original)
    }

    @MainActor
    func testInspectorWidthAcrossPagesAndRangeModes() throws {
        _ = NSApplication.shared
        let session = PlotSession()
        session.selectedInspectorTab = .style
        session.config = PlotConfig(variableName: "group/value")
        XCTAssertEqual(session.config?.exportName, "group_value")
        let host = NSHostingView(rootView: PlotInspectorView(workspace: .shared, session: session))
        host.frame = NSRect(x: 0, y: 0, width: 295, height: 900)
        host.layoutSubtreeIfNeeded()
        let initialWidth = host.fittingSize.width
        XCTAssertGreaterThan(initialWidth, 0)
        let tabs = try XCTUnwrap(findView(NSSegmentedControl.self, in: host))
        XCTAssertEqual(tabs.label(forSegment: 0), "Info")
        let tabWidth = tabs.frame.width
        for tab in [InspectorTab.map, .info, .style] {
            session.selectedInspectorTab = tab
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, initialWidth, accuracy: 0.5)
            XCTAssertTrue(tabs.isDescendant(of: host))
            XCTAssertEqual(tabs.frame.width, tabWidth, accuracy: 0.5)
            XCTAssertEqual(tabs.label(forSegment: tabs.selectedSegment), tab.rawValue)
        }
        for mode in [ColorRangeMode.manual, .symmetric, .automatic] {
            session.config?.setRangeMode(mode, displayedRange: [-123456.789012, 987654.321098])
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, initialWidth, accuracy: 0.5)
        }
    }

    @MainActor
    func testStyleCardEdgesStayAlignedAsContentChanges() throws {
        _ = NSApplication.shared
        let session = PlotSession()
        session.selectedInspectorTab = .style
        session.config = PlotConfig(variableName: "group/value")
        let host = NSHostingView(rootView: PlotInspectorView(workspace: .shared, session: session))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 295, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        // Measure controls inside the cards. The split view can stay still
        // even if every card shifts when a scrollbar appears.
        func checkEdges(width: CGFloat, height: CGFloat) throws -> CGRect {
            window.setContentSize(NSSize(width: width, height: height))
            host.layoutSubtreeIfNeeded()
            let field = try XCTUnwrap(findView(NSTextField.self, in: host) {
                $0.isEditable && $0.stringValue == session.config?.title
            })
            let rect = field.convert(field.bounds, to: host)
            XCTAssertGreaterThan(rect.width, width - 80)
            XCTAssertGreaterThan(rect.minX, 0)
            XCTAssertLessThan(rect.maxX, width)
            if session.config?.cptCategorical == false {
                let range = try XCTUnwrap(findView(NSSegmentedControl.self, in: host) {
                    $0.label(forSegment: 0) == ColorRangeMode.automatic.rawValue
                })
                let rangeRect = range.convert(range.bounds, to: host)
                XCTAssertEqual(rangeRect.midX, rect.midX, accuracy: 1)
                XCTAssertEqual(rangeRect.width, rect.width, accuracy: 6)
            }
            return rect
        }

        for width: CGFloat in [265, 295, 360] {
            session.config?.title = "Altitude"
            let initial = try checkEdges(width: width, height: 900)
            for mode in [ColorRangeMode.manual, .symmetric, .automatic] {
                session.config?.setRangeMode(mode, displayedRange: [-123456.789, 987654.321])
                session.config?.title = String(repeating: "altitude ", count: 40)
                session.config?.cptReverse.toggle()
                session.isRendering.toggle()
                session.config?.cptContinuous = mode == .automatic
                session.config?.cptCategorical = mode == .symmetric
                let changed = try checkEdges(width: width, height: 420)
                XCTAssertEqual(changed.minX, initial.minX, accuracy: 0.5)
                XCTAssertEqual(changed.maxX, initial.maxX, accuracy: 0.5)
            }
        }
    }

    @MainActor
    func testInspectorStartsOnInfoAndUsesEqualTabs() throws {
        _ = NSApplication.shared
        let session = PlotSession()
        XCTAssertEqual(session.selectedInspectorTab, .info)
        let host = NSHostingView(rootView: InspectorTabs(selection: .constant(.map), hasPlot: false))
        host.frame = NSRect(x: 0, y: 0, width: 265, height: 26)
        host.layoutSubtreeIfNeeded()
        let tabs = try XCTUnwrap(findView(NSSegmentedControl.self, in: host))
        XCTAssertEqual((0..<3).map { tabs.label(forSegment: $0) }, ["Info", "Map", "Style"])
        XCTAssertEqual(tabs.selectedSegment, 0)
        XCTAssertEqual(tabs.segmentDistribution, .fillEqually)
        XCTAssertFalse(tabs.isEnabled(forSegment: 1))
        host.rootView = InspectorTabs(selection: .constant(.style), hasPlot: true)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(tabs.isEnabled(forSegment: 1))
        XCTAssertEqual(tabs.selectedSegment, 2)
    }

    @MainActor
    func testCDLWrapTogglePreservesLongLinesAndSelection() throws {
        _ = NSApplication.shared
        let raw = "netcdf example {\n" + String(repeating: "long_attribute_123 ", count: 300) + "\n}"
        let host = NSHostingView(rootView: CDLTextView(text: raw, wrapLines: true))
        host.frame = NSRect(x: 0, y: 0, width: 680, height: 400)
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(findView(NSTextView.self, in: host))
        let container = try XCTUnwrap(view.textContainer)
        let layout = try XCTUnwrap(view.layoutManager)
        let selection = NSRange(location: 2, length: 6)
        view.setSelectedRange(selection)
        for wrap in [false, true, false] {
            host.rootView = CDLTextView(text: raw, wrapLines: wrap)
            host.layoutSubtreeIfNeeded()
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container)
            XCTAssertEqual(view.string, raw)
            XCTAssertEqual(view.selectedRange(), selection)
            XCTAssertEqual(view.enclosingScrollView?.hasHorizontalScroller, !wrap)
            XCTAssertGreaterThan(used.height, 30)
            XCTAssertGreaterThan(view.bounds.width, 100)
            if wrap {
                XCTAssertLessThanOrEqual(used.width, 680)
                XCTAssertGreaterThan(used.height, 400)
            } else {
                XCTAssertGreaterThan(used.width, 10000)
                XCTAssertGreaterThanOrEqual(view.bounds.width, used.width)
                XCTAssertLessThan(used.height, 100)
            }
        }
        host.rootView = CDLTextView(text: "short result", wrapLines: false)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.string, "short result")
        XCTAssertGreaterThan(view.bounds.width, 1)
    }

    func testQuickImageExporterPNGJPEGAndTIFF() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("graticule_quick_export_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 8,
            pixelsHigh: 8,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let srcURL = dir.appendingPathComponent("preview.png")
        try pngData.write(to: srcURL)

        let outPNG = dir.appendingPathComponent("out.png")
        let outJPG = dir.appendingPathComponent("out.jpg")
        let outTIF = dir.appendingPathComponent("out.tiff")

        try QuickImageExporter.exportPreviewImage(from: srcURL.path, to: outPNG)
        try QuickImageExporter.exportPreviewImage(from: srcURL.path, to: outJPG)
        try QuickImageExporter.exportPreviewImage(from: srcURL.path, to: outTIF)

        XCTAssertEqual(try Data(contentsOf: outPNG), pngData)
        let jpgBytes = try Data(contentsOf: outJPG)
        XCTAssertGreaterThan(jpgBytes.count, 100)
        XCTAssertEqual(jpgBytes.prefix(2), Data([0xFF, 0xD8]))
        let tifBytes = try Data(contentsOf: outTIF)
        XCTAssertGreaterThan(tifBytes.count, 100)
    }

    @MainActor
    func testSSHHostAndPathParsing() {
        let shorthand = SSHTunnelManager.parseHostAndPath("cluster.example:~/data/models", rootPath: "")
        XCTAssertEqual(shorthand.host, "cluster.example")
        XCTAssertEqual(shorthand.root, "~/data/models")

        let explicit = SSHTunnelManager.parseHostAndPath("user@hpc", rootPath: "/data/grids")
        XCTAssertEqual(explicit.host, "user@hpc")
        XCTAssertEqual(explicit.root, "/data/grids")

        let fallback = SSHTunnelManager.parseHostAndPath("myhost", rootPath: "")
        XCTAssertEqual(fallback.host, "myhost")
        XCTAssertEqual(fallback.root, "~")

        XCTAssertEqual(SSHTunnelManager.remotePathExpr("~/data/my models"), "\"$HOME/data/my models\"")
        XCTAssertEqual(SSHTunnelManager.remotePathExpr("/abs/path"), "'/abs/path'")
    }

    func testRemoteHTTPRPCClientIntegration() async throws {
        func findRepoRoot(startingAt start: URL) -> URL? {
            var dir = start.standardizedFileURL
            for _ in 0..<8 {
                if FileManager.default.fileExists(atPath: dir.appendingPathComponent("graticule/__init__.py").path) {
                    return dir
                }
                let parent = dir.deletingLastPathComponent()
                if parent == dir { break }
                dir = parent
            }
            return nil
        }
        guard let repoRoot = findRepoRoot(startingAt: URL(fileURLWithPath: #filePath).deletingLastPathComponent())
            ?? findRepoRoot(startingAt: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)) else {
            XCTFail("Could not locate graticule repo root from \(#filePath) or \(FileManager.default.currentDirectoryPath)")
            return
        }
        guard let python = BackendEnvironment.detectPythonPath() else {
            throw XCTSkip("Python runtime not available")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("graticule_swift_remote_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = Process()
        server.executableURL = URL(fileURLWithPath: python)
        server.arguments = [
            "-B", "-m", "graticule", "serve",
            "--host", "127.0.0.1",
            "--port", "0",
            "--idle-timeout", "30",
            "--root", tempDir.path,
            "--json-startup"
        ]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = repoRoot.path
        env["PYTHONUNBUFFERED"] = "1"
        server.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        server.standardOutput = outPipe
        server.standardError = errPipe
        try server.run()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }

        var lineData = Data()
        while let byte = try outPipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            if byte[0] == 0x0A { break }
            lineData.append(byte)
        }
        let line = String(decoding: lineData, as: UTF8.self)
        let errText = line.hasPrefix("GRATICULE_READY ")
            ? ""
            : String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(line.hasPrefix("GRATICULE_READY "), "Unexpected startup line: \(line)\nstderr: \(errText)")
        let jsonData = Data(line.dropFirst("GRATICULE_READY ".count).utf8)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let port = try XCTUnwrap(obj["port"] as? Int)
        let token = obj["token"] as? String
        let baseURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))

        let rpc = RPCClient()
        let config = RemoteConnectionConfig(
            baseURL: baseURL,
            token: token,
            label: "test-remote",
            rootDir: tempDir.path,
            webURL: baseURL,
            isSSHManaged: false,
            sshHost: nil,
            remotePID: nil
        )
        await rpc.configureRemote(config)
        let info = try await rpc.ping()
        XCTAssertFalse(info.gmtVersion.isEmpty)
        XCTAssertFalse(info.gmtBin.isEmpty)
        let listing = try await rpc.listRemoteDirectory(path: nil)
        XCTAssertEqual(listing.dir, tempDir.path)
        await rpc.clearRemote()
    }

    @MainActor
    func testWorkspaceIsolationAndOptionBTabbing() {
        let localA = WorkspaceManager(isPrimaryLocal: false, ownsRPC: false)
        let localB = WorkspaceManager(isPrimaryLocal: false, ownsRPC: false)
        XCTAssertNotEqual(localA.id, localB.id)
        XCTAssertNotEqual(localA.tabbingIdentifier, localB.tabbingIdentifier)

        localA.datasets = [DatasetMeta(
            filePath: "/tmp/a.nc",
            fileName: "a.nc",
            dimensions: [:],
            dimensionCoords: [:],
            globalAttrs: [],
            variables: []
        )]
        XCTAssertEqual(localA.datasets.count, 1)
        XCTAssertTrue(localB.datasets.isEmpty)
    }

    @MainActor
    func testCLIHandoffURLConsumesAndRemovesFile() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("graticule_handoff_test_\(UUID().uuidString).json")
        let json = """
        {
          "base_url": "http://127.0.0.1:9999",
          "token": "abc123",
          "label": "cluster:/data",
          "root_dir": "/data",
          "initial_files": ["/data/grid.nc"],
          "is_remote": true,
          "ssh_host": "cluster"
        }
        """
        try Data(json.utf8).write(to: fileURL)
        var components = URLComponents()
        components.scheme = "graticule"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "handoff", value: fileURL.path)]
        let url = try XCTUnwrap(components.url)

        let payload = try AppWorkspaceRegistry.consumeHandoffURL(url)
        XCTAssertEqual(payload.baseURL, "http://127.0.0.1:9999")
        XCTAssertEqual(payload.token, "abc123")
        XCTAssertEqual(payload.initialFiles, ["/data/grid.nc"])
        XCTAssertTrue(payload.isRemote)
        XCTAssertEqual(payload.sshHost, "cluster")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testCommandLineInstallerSymlinkLifecycle() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("graticule_cli_install_\(UUID().uuidString)", isDirectory: true)
        let fakeAppBin = dir.appendingPathComponent("Graticule.app/Contents/Resources/bin", isDirectory: true)
        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeAppBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let launcher = fakeAppBin.appendingPathComponent("graticule")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: launcher)
        let installedPath = try CommandLineInstaller.install(destinationDir: binDir, launcherURL: launcher)
        XCTAssertEqual(installedPath, binDir.appendingPathComponent("graticule").path)

        let st = CommandLineInstaller.status(launcherURL: launcher, searchPaths: [installedPath])
        XCTAssertEqual(st.installedPath, installedPath)
        XCTAssertTrue(st.pointsToCurrentBundle)

        let removed = try CommandLineInstaller.uninstall(searchPaths: [installedPath], appBundleOnly: true)
        XCTAssertEqual(removed, [installedPath])
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedPath))
    }

    @MainActor
    func testLocalHandoffAndRememberedBrowseDir() throws {
        let localPayload = CLIHandoffPayload(
            baseURL: "http://127.0.0.1:9123",
            token: "tok",
            label: "models",
            rootDir: "/tmp/models",
            initialFiles: [],
            isRemote: false
        )
        let ws = WorkspaceManager(isPrimaryLocal: false, ownsRPC: false)
        _ = try AppWorkspaceRegistry.configureWorkspaceForHandoff(localPayload, workspace: ws)
        XCTAssertNil(ws.remoteConnection)
        XCTAssertEqual(ws.localRootDir, "/tmp/models")
        XCTAssertEqual(ws.browseRootDir, "/tmp/models")

        defer {
            if let key = ws.browserPersistenceKey {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        ws.rememberBrowsedDir("/tmp/models/sub")
        XCTAssertEqual(ws.resolvedInitialBrowseDir(), "/tmp/models/sub")

        // Out-of-root saved directory must be ignored and fall back to root
        ws.lastBrowsedDir = "/etc"
        if let key = ws.browserPersistenceKey {
            UserDefaults.standard.set("/etc", forKey: key)
        }
        XCTAssertEqual(ws.resolvedInitialBrowseDir(), "/tmp/models")

        // Remote handoff keeps remoteConnection set and clears localRootDir
        let remotePayload = CLIHandoffPayload(
            baseURL: "http://127.0.0.1:9124",
            token: "rtok",
            label: "cluster:/data",
            rootDir: "/data",
            initialFiles: [],
            isRemote: true
        )
        let rws = WorkspaceManager(isPrimaryLocal: false, ownsRPC: false)
        _ = try AppWorkspaceRegistry.configureWorkspaceForHandoff(remotePayload, workspace: rws)
        XCTAssertNotNil(rws.remoteConnection)
        XCTAssertEqual(rws.remoteConnection?.shortHost, "cluster")
        XCTAssertEqual(rws.remoteConnection?.shortRootName, "data")
        XCTAssertNil(rws.localRootDir)
        XCTAssertEqual(rws.browseRootDir, "/data")

        let cfgWithExplicitHost = RemoteConnectionConfig(
            baseURL: URL(string: "http://127.0.0.1:9125")!,
            token: nil,
            label: "user@hpc:/long/nested/models",
            rootDir: "/long/nested/models",
            webURL: URL(string: "http://127.0.0.1:9125")!,
            isSSHManaged: true,
            sshHost: "hpc",
            remotePID: 42
        )
        XCTAssertEqual(cfgWithExplicitHost.shortHost, "hpc")
        XCTAssertEqual(cfgWithExplicitHost.shortRootName, "models")
    }

    func testReleaseBundleDecoding() throws {
        let json = """
        {
          "releases": [
            {
              "version": "0.9.0",
              "date": "2026-12-21",
              "title": "WebUI & SSH",
              "highlights": ["Open with `graticule`."]
            }
          ],
          "guide": [
            {
              "heading": "Using Graticule from the Shell",
              "items": ["Run `graticule --web data.nc`."]
            }
          ]
        }
        """
        let bundle = try ReleaseBundle.decode(from: Data(json.utf8))
        XCTAssertEqual(bundle.releases.count, 1)
        XCTAssertEqual(bundle.releases.first?.version, "0.9.0")
        XCTAssertEqual(bundle.guide.count, 1)
        XCTAssertEqual(bundle.guide.first?.heading, "Using Graticule from the Shell")

        let legacyJSON = """
        [{"version": "0.8.3", "date": "2026-01-01", "title": "Legacy", "highlights": ["Old note"]}]
        """
        let legacyBundle = try ReleaseBundle.decode(from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacyBundle.releases.first?.version, "0.8.3")
        XCTAssertTrue(legacyBundle.guide.isEmpty)
    }

    @MainActor
    private func findView<T: NSView>(_ type: T.Type, in view: NSView, matching: (T) -> Bool = { _ in true }) -> T? {
        if let result = view as? T, matching(result) { return result }
        for child in view.subviews {
            if let result = findView(type, in: child, matching: matching) { return result }
        }
        return nil
    }
}
