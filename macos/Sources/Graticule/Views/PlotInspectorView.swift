import SwiftUI

struct PlotInspectorView: View {
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var session: PlotSession

    @State private var advancedExpanded = false
    @State private var customProjectionText = ""
    @State private var customCptText = ""
    @State private var centerLonText = ""
    @State private var levelsText = "16"

    var body: some View {
        VStack(spacing: 0) {
            InspectorTabs(selection: $session.selectedInspectorTab, hasPlot: session.config != nil)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            Divider()

            // The split view owns the width. Never feed a page's intrinsic
            // size (including the active field editor) back to the divider.
            GeometryReader { bounds in
                inspectorPage(width: bounds.size.width)
                    .frame(width: bounds.size.width, height: bounds.size.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: session.config?.projection) { newValue in
            customProjectionText = newValue ?? ""
            centerLonText = ProjectionCenterHelper.formattedCentralMeridian(from: newValue ?? "")
        }
        .onChange(of: session.config?.cpt) { newValue in
            customCptText = newValue ?? ""
        }
        .onChange(of: session.config?.cptLevels) { newValue in
            if let newValue {
                levelsText = "\(newValue)"
            }
        }
        .onAppear {
            customProjectionText = session.config?.projection ?? ""
            centerLonText = ProjectionCenterHelper.formattedCentralMeridian(from: session.config?.projection ?? "")
            customCptText = session.config?.cpt ?? ""
            levelsText = "\(session.config?.cptLevels ?? 16)"
        }
    }

    @ViewBuilder
    private func inspectorPage(width: CGFloat) -> some View {
        switch session.config == nil ? InspectorTab.info : session.selectedInspectorTab {
        case .map:
            mapInspectorForm(width: width)
        case .style:
            styleInspectorForm(width: width)
        case .info:
            DatasetInfoView(workspace: workspace, session: session)
        }
    }

    private func binding<Value>(
        _ keyPath: WritableKeyPath<PlotConfig, Value>,
        autoRender: Bool = true,
        afterSet: (() -> Void)? = nil
    ) -> Binding<Value> {
        Binding(
            get: {
                session.config?[keyPath: keyPath] ?? PlotConfig()[keyPath: keyPath]
            },
            set: { newValue in
                guard session.config != nil else { return }
                session.config?[keyPath: keyPath] = newValue
                afterSet?()
                if autoRender {
                    session.scheduleRender(delayMs: 360)
                }
            }
        )
    }

    private func regionBoundBinding(index: Int) -> Binding<Double> {
        Binding(
            get: {
                guard let region = session.config?.region, region.indices.contains(index) else {
                    return [0, 360, -90, 90][index]
                }
                return region[index]
            },
            set: { newValue in
                guard var region = session.config?.region ?? [0, 360, -90, 90] as [Double]?,
                      region.indices.contains(index) else { return }
                region[index] = newValue
                session.config?.region = region
            }
        )
    }

    private func commitRegionBounds() {
        Task {
            if let region = session.config?.region,
               region.count == 4,
               region[1] > region[0],
               region[3] > region[2],
               region != session.regionHistory.current?.region {
                await workspace.applySubregion(
                    inSession: session.id,
                    region: region,
                    explicitProjection: session.config?.projectionMode == "manual" ? session.config?.projection : nil,
                    openInNewWorkspace: false
                )
            } else {
                await session.refreshRecommendations()
                await session.renderNow()
            }
        }
    }

    // Size every card from the viewport, independent of the widest control,
    // focus rings and whether the content currently needs a scrollbar.
    private func inspectorForm<Content: View>(width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        let inset: CGFloat = 14
        let gutter = NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                content()
            }
            .frame(width: max(0, width - 2 * inset - gutter), alignment: .leading)
            .padding([.leading, .vertical], inset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    private func inspectorCard<Content: View>(_ title: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            content()
        }
        .padding(10)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func inspectorToggle(_ label: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(label).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func mapInspectorForm(width: CGFloat) -> some View {
        let isGeo = session.config?.isGeographic ?? true
        let currentProj = session.config?.projection ?? ""
        inspectorForm(width: width) {
            inspectorCard("Projection") {
                if isGeo {
                    inspectorToggle("Auto-select projection", isOn: Binding(
                        get: { session.config?.projectionMode == "auto" },
                        set: { isAuto in
                            session.config?.projectionMode = isAuto ? "auto" : "manual"
                            Task {
                                await session.refreshRecommendations()
                                await session.renderNow()
                            }
                        }
                    ))
                }

                let options = session.recommendedProjections
                Picker("Preset", selection: Binding(
                    get: { currentProj },
                    set: { newCode in
                        session.config?.projection = newCode
                        session.config?.projectionMode = "manual"
                        customProjectionText = newCode
                        centerLonText = ProjectionCenterHelper.formattedCentralMeridian(from: newCode)
                        session.scheduleRender(delayMs: 250)
                    }
                )) {
                    ForEach(options) { opt in
                        Text(opt.label).tag(opt.code)
                    }
                    if !currentProj.isEmpty,
                       !options.contains(where: { $0.code == currentProj }) {
                        Text("Custom (\(currentProj))").tag(currentProj)
                    }
                }

                if isGeo && ProjectionCenterHelper.supportsCentralMeridian(currentProj) {
                    let currentLon0 = ProjectionCenterHelper.extractCentralMeridian(from: currentProj)
                    HStack(spacing: 6) {
                        Text("Center")
                            .help("Central meridian (longitude)")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button("0°") {
                            applyCenterLon(0.0)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(currentLon0.map { abs($0) < 1e-6 } == true ? .accentColor : nil)

                        Button("180°") {
                            applyCenterLon(180.0)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(currentLon0.map { abs(abs($0) - 180.0) < 1e-6 } == true ? .accentColor : nil)

                        TextField("", text: $centerLonText, prompt: Text("lon0"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospacedDigit())
                            .frame(width: 56)
                            .onSubmit {
                                let cleaned = centerLonText
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                    .replacingOccurrences(of: "°", with: "")
                                if let val = Double(cleaned), val.isFinite, (-360.0...360.0).contains(val) {
                                    applyCenterLon(val)
                                }
                            }
                    }
                }

                HStack {
                    Text("GMT -J")
                        .foregroundStyle(.secondary)
                    TextField("Projection", text: $customProjectionText, prompt: Text(isGeo ? "e.g. M16c" : "e.g. X16c/10c"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .onSubmit {
                            let code = customProjectionText.trimmingCharacters(in: .whitespacesAndNewlines)
                                .replacingOccurrences(of: "^-J", with: "", options: .regularExpression)
                            guard !code.isEmpty else { return }
                            session.config?.projection = code
                            session.config?.projectionMode = "manual"
                            centerLonText = ProjectionCenterHelper.formattedCentralMeridian(from: code)
                            session.scheduleRender(delayMs: 100)
                        }
                }
            }

            inspectorCard(isGeo ? "Region (-R)" : "Data Bounds (-R)") {
                Grid(horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        boundField(isGeo ? "W" : "X min", index: 0)
                        boundField(isGeo ? "E" : "X max", index: 1)
                    }
                    GridRow {
                        boundField(isGeo ? "S" : "Y min", index: 2)
                        boundField(isGeo ? "N" : "Y max", index: 3)
                    }
                }
                .padding(.vertical, 2)

                HStack {
                    Button("Apply Bounds") {
                        commitRegionBounds()
                    }
                    Spacer()
                    Button("Full Extent") {
                        Task { await session.resetRegionToFullExtent() }
                    }
                }
            }

            inspectorCard(isGeo ? "Overlays & Masking" : "Frame & Colorbar") {
                if isGeo {
                    Picker("Mask area", selection: binding(\.maskMode)) {
                        Text("None").tag("none")
                        Text("Hide land (ocean only)").tag("land")
                        Text("Hide ocean (land only)").tag("ocean")
                    }
                    if session.config?.maskMode != "none" {
                        optionField("Mask fill", \.maskColor)
                    }
                    inspectorToggle("Coastlines", isOn: binding(\.showCoast))

                    let cnEnabled = workspace.environment.enableCNBorders
                    Picker("Borders", selection: Binding(
                        get: {
                            let raw = session.config?.borderMode ?? "none"
                            if cnEnabled { return raw }
                            if raw == "gmt_global" || raw.hasPrefix("global_cn_") {
                                return "gmt_global"
                            }
                            return "none"
                        },
                        set: { newMode in
                            guard session.config != nil else { return }
                            session.config?.borderMode = newMode
                            session.config?.showBorders = (newMode == "gmt_global" || newMode == "global_cn_l1" || newMode == "global_cn_la")
                            session.config?.cnBorderDir = workspace.environment.cnBorderDirOverride
                            session.scheduleRender(delayMs: 250)
                        }
                    )) {
                        Text("None").tag("none")
                        Text("GMT Built-in (-N1)").tag("gmt_global")
                        if cnEnabled {
                            Divider()
                            Text("CN-border L1 (National + 10-dash)").tag("cn_l1")
                            Text("CN-border La (+ Provinces)").tag("cn_la")
                            Text("Global + CN-border L1").tag("global_cn_l1")
                            Text("Global + CN-border La").tag("global_cn_la")
                        }
                    }

                    let activeBorder = session.config?.borderMode ?? "none"
                    if cnEnabled && activeBorder.contains("cn_") {
                        optionField("Border pen", \.borderPen)
                        if workspace.cnBorderStatus?.installed != true {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("GMT-China CN-border dataset not found locally.")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                HStack(spacing: 8) {
                                    Button {
                                        Task { await workspace.downloadCNBorder(reRenderSessionID: session.id) }
                                    } label: {
                                        if workspace.isDownloadingCNBorder {
                                            HStack(spacing: 6) {
                                                ProgressView().controlSize(.small)
                                                Text("Downloading…")
                                            }
                                        } else {
                                            Label("Download CN-border", systemImage: "arrow.down.circle")
                                        }
                                    }
                                    .disabled(workspace.isDownloadingCNBorder)

                                    Button("Import ZIP…") {
                                        Task { await workspace.importCNBorderZip(reRenderSessionID: session.id) }
                                    }
                                    .disabled(workspace.isDownloadingCNBorder)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                inspectorToggle("Frame & tick labels", isOn: binding(\.showFrame))
                inspectorToggle("Gridlines", isOn: binding(\.showGrid))
                inspectorToggle("Colorbar", isOn: binding(\.showColorbar))

                if isGeo {
                    Picker("Coast detail", selection: binding(\.coastResolution)) {
                        Text("Crude").tag("c")
                        Text("Low").tag("l")
                        Text("Intermediate").tag("i")
                        Text("High").tag("h")
                        Text("Full").tag("f")
                        Text("Auto").tag("a")
                    }
                }
            }
        }
    }

    private func applyCenterLon(_ lon0: Double) {
        guard var cfg = session.config else { return }
        let updatedProj = ProjectionCenterHelper.applyingCentralMeridian(lon0, to: cfg.projection)
        cfg.projection = updatedProj
        cfg.projectionMode = "manual"
        cfg.region = ProjectionCenterHelper.shiftedGlobalRegion(cfg.region, lon0: lon0)
        session.config = cfg
        customProjectionText = updatedProj
        centerLonText = ProjectionCenterHelper.formattedCentralMeridian(from: updatedProj)
        session.scheduleRender(delayMs: 120)
    }

    @ViewBuilder
    private func boundField(_ label: String, index: Int) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: label.count > 2 ? 38 : 16, alignment: .leading)
            TextField(
                "",
                value: regionBoundBinding(index: index),
                format: .number.precision(.fractionLength(0...4)),
                prompt: Text(label)
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.caption.monospacedDigit())
            .frame(maxWidth: .infinity)
            .onSubmit {
                commitRegionBounds()
            }
        }
    }

    private var isTrack: Bool {
        workspace.variable(named: session.variableName, inDataset: session.datasetPath)?.isTrack == true
    }

    @ViewBuilder
    private func styleInspectorForm(width: CGFloat) -> some View {
        inspectorForm(width: width) {
            inspectorCard("Palette (-C)") {
                let builtIn = GMTColorPalettes.builtInNames
                let currentCpt = session.config?.cpt ?? "turbo"

                Picker("Palette", selection: Binding(
                    get: { builtIn.contains(currentCpt) ? currentCpt : "__custom__" },
                    set: { picked in
                        guard picked != "__custom__" else { return }
                        session.config?.cpt = picked
                        customCptText = picked
                        session.scheduleRender(delayMs: 250)
                    }
                )) {
                    ForEach(builtIn, id: \.self) { name in
                        Text(name).tag(name)
                    }
                    if !builtIn.contains(currentCpt) {
                        Text("Custom").tag("__custom__")
                    }
                }

                GMTColorPalettes.gradient(for: currentCpt)
                    .scaleEffect(x: session.config?.cptReverse == true ? -1 : 1, y: 1)
                    .frame(height: 12)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
                    )

                HStack {
                    Text("Custom / .cpt")
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    TextField("Custom palette", text: $customCptText, prompt: Text("palette or .cpt"))
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            let trimmed = customCptText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            session.config?.cpt = trimmed
                            session.scheduleRender(delayMs: 120)
                        }
                }

                let modeTag = (session.config?.cptCategorical == true) ? "categorical" : ((session.config?.cptContinuous ?? true) ? "continuous" : "discrete")
                Picker("Mode", selection: Binding(
                    get: { modeTag },
                    set: { mode in
                        guard session.config != nil else { return }
                        if mode == "categorical" {
                            session.config?.cptCategorical = true
                            session.config?.cptContinuous = false
                            session.config?.interpolation = "n"
                            if let cur = session.config?.cpt, ["turbo", "rainbow", "panoply"].contains(cur) {
                                session.config?.cpt = "categorical"
                                customCptText = "categorical"
                            }
                        } else if mode == "discrete" {
                            session.config?.cptCategorical = false
                            session.config?.cptContinuous = false
                        } else {
                            session.config?.cptCategorical = false
                            session.config?.cptContinuous = true
                        }
                        session.scheduleRender(delayMs: 200)
                    }
                )) {
                    Text("Continuous").tag("continuous")
                    Text("Discrete").tag("discrete")
                    Text("Categorical").tag("categorical")
                }
                .pickerStyle(.menu)

                if session.config?.cptCategorical == false && session.config?.cptContinuous == false {
                    HStack(spacing: 8) {
                        Text("Levels")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        TextField("", text: $levelsText, prompt: Text("2–256"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospacedDigit())
                            .multilineTextAlignment(.trailing)
                            .frame(width: 56)
                            .onSubmit {
                                if let raw = Int(levelsText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                                    let clamped = min(256, max(2, raw))
                                    levelsText = "\(clamped)"
                                    session.config?.cptLevels = clamped
                                    session.scheduleRender(delayMs: 120)
                                } else {
                                    levelsText = "\(session.config?.cptLevels ?? 16)"
                                }
                            }
                        Stepper(
                            "",
                            value: Binding(
                                get: { session.config?.cptLevels ?? 16 },
                                set: { newVal in
                                    let clamped = min(256, max(2, newVal))
                                    levelsText = "\(clamped)"
                                    session.config?.cptLevels = clamped
                                    session.scheduleRender(delayMs: 250)
                                }
                            ),
                            in: 2...256
                        )
                        .labelsHidden()
                    }
                }

                inspectorToggle("Reverse palette (-Ic)", isOn: binding(\.cptReverse))
            }

            if session.config?.cptCategorical == true {
                let count = session.config?.flagValues.count ?? 0
                inspectorCard("Categorical Flags") {
                    Text(count > 0
                         ? "Auto-assigning discrete colors for \(count) CF flag values."
                         : "Assigning distinct qualitative colors per unique value.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                inspectorCard("Color Range (-T)") {
                    let mode = session.config?.rangeMode ?? .automatic
                    let limits = session.config?.cptRange ?? session.currentRender?.resolvedConfig.cptRange
                    InspectorSegments(label: "Color range", options: ColorRangeMode.allCases, selection: Binding(
                        get: { mode },
                        set: { newMode in
                            session.config?.setRangeMode(newMode, displayedRange: limits)
                            session.scheduleRender(delayMs: 150)
                        }
                    ), controlSize: .small)
                    .frame(minWidth: 0, maxWidth: .infinity)

                    // Keep the same row and its sizing in every mode, even during a scan.
                    HStack(spacing: 8) {
                        rangeField("Min", index: 0, limits: limits)
                        rangeField("Max", index: 1, limits: limits)
                    }
                    .disabled(mode != .manual)
                    if mode == .manual, let limits, limits.count == 2, limits[0] >= limits[1] {
                        Text("Min must be less than Max.").font(.caption).foregroundStyle(.red)
                    }
                }
            }

            inspectorCard("Labels") {
                labelField("Title", \.title)
                labelField("Colorbar label", \.colorbarTitle)
                if !isTrack {
                    optionField("NaN color", \.nanColor)
                }
            }

            inspectorCard {
                DisclosureGroup("Advanced GMT Options", isExpanded: $advancedExpanded) {
                    sizeStepper("Title size", \.titleSize, in: 6...48)
                    sizeStepper("Tick size", \.annotationSize, in: 6...36)
                    sizeStepper("Label size", \.labelSize, in: 6...36)

                    HStack(spacing: 6) {
                        Text("X / Y ticks")
                            .foregroundStyle(.secondary)
                            .frame(width: 90, alignment: .leading)
                        TextField("", value: binding(\.xInterval), format: .number, prompt: Text("Auto"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 0, maxWidth: .infinity)
                        TextField("", value: binding(\.yInterval), format: .number, prompt: Text("Auto"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 0, maxWidth: .infinity)
                    }

                    optionField("Frame sides", \.frameSides)
                    optionField("Coast pen", \.coastPen)

                    if !isTrack {
                        Picker("Grid resampling", selection: binding(\.interpolation)) {
                            Text("Bicubic").tag("c")
                            Text("Bilinear").tag("l")
                            Text("Nearest neighbor").tag("n")
                            Text("B-spline").tag("b")
                        }
                    }

                    Stepper(value: binding(\.dpi), in: 72...600, step: 25) {
                        HStack {
                            Text("Preview DPI")
                            Spacer()
                            Text("\(session.config?.dpi ?? 200)").monospacedDigit()
                        }
                    }
                    Text("Fast previews fit the canvas up to this DPI. Export quality is independent of window size.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if !isTrack {
                        inspectorToggle("Fast preview for large grids", isOn: binding(\.preview))
                    }

                    optionField(isTrack ? "plot args" : "grdimage args", \.extraArgs)
                    optionField("makecpt args", \.makecptArgs)
                    optionField("coast args", \.coastArgs)
                    optionField("colorbar args", \.colorbarArgs)
                    optionField("gmt.conf", \.gmtConf)

                    HStack {
                        Button("Plain Frame") {
                            appendGmtConf("MAP_FRAME_TYPE=plain")
                        }
                        Button("D:M:S") {
                            appendGmtConf("FORMAT_GEO_MAP=ddd:mm:ssF")
                        }
                        Spacer()
                        Button("Clear") {
                            session.config?.extraArgs = ""
                            session.config?.makecptArgs = ""
                            session.config?.coastArgs = ""
                            session.config?.colorbarArgs = ""
                            session.config?.gmtConf = ""
                            session.scheduleRender(delayMs: 150)
                        }
                    }
                    .font(.caption)
                }
                .disclosureGroupStyle(InspectorDisclosureStyle())
            }
        }
    }

    private func sizeStepper(_ label: String, _ keyPath: WritableKeyPath<PlotConfig, Double>,
                             in range: ClosedRange<Double>) -> some View {
        Stepper(value: binding(keyPath), in: range) {
            HStack {
                Text(label)
                Spacer()
                Text("\(Int(session.config?[keyPath: keyPath] ?? range.lowerBound)) pt").monospacedDigit()
            }
        }
    }

    private func labelField(_ label: String, _ keyPath: WritableKeyPath<PlotConfig, String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            TextField(label, text: binding(keyPath), prompt: Text(""))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 0, maxWidth: .infinity)
                .help(session.config?[keyPath: keyPath] ?? "")
        }
    }

    private func optionField(_ label: String, _ keyPath: WritableKeyPath<PlotConfig, String>) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
            TextField(label, text: binding(keyPath), prompt: Text(""))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(.callout, design: .monospaced))
                .frame(minWidth: 0, maxWidth: .infinity)
        }
    }

    private func rangeField(_ label: String, index: Int, limits: [Double]?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).foregroundStyle(.secondary)
            TextField(label, value: Binding<Double?>(
                get: { limits?.count == 2 ? limits?[index] : nil },
                set: { value in
                    guard var range = session.config?.cptRange, range.count == 2,
                          let value, value.isFinite else { return }
                    range[index] = value
                    session.config?.cptRange = range
                    if range[0] < range[1] { session.scheduleRender() }
                }
            ), format: .number.precision(.significantDigits(1...10)))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 0, maxWidth: .infinity)
        }
        .font(.caption.monospacedDigit())
    }

    private func appendGmtConf(_ pair: String) {
        guard var conf = session.config?.gmtConf else { return }
        let key = pair.split(separator: "=").first.map(String.init) ?? ""
        var entries = conf.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        entries.removeAll { $0.hasPrefix("\(key)=") }
        entries.append(pair)
        conf = entries.joined(separator: ", ")
        session.config?.gmtConf = conf
        session.scheduleRender(delayMs: 150)
    }
}

// Keep native keyboard navigation and give every tab the same hit area.
struct InspectorTabs: View {
    @Binding var selection: InspectorTab
    let hasPlot: Bool

    var body: some View {
        InspectorSegments(label: "Inspector", options: InspectorTab.allCases,
                          selection: hasPlot ? $selection : .constant(.info),
                          isEnabled: { hasPlot || $0 == .info })
    }
}

private struct InspectorSegments<Option: RawRepresentable & Equatable>: NSViewRepresentable where Option.RawValue == String {
    let label: String
    let options: [Option]
    @Binding var selection: Option
    var controlSize: NSControl.ControlSize = .regular
    var isEnabled: (Option) -> Bool = { _ in true }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: options.map(\.rawValue),
                                         trackingMode: .selectOne, target: context.coordinator,
                                         action: #selector(Coordinator.selectSegment(_:)))
        control.controlSize = controlSize
        control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setAccessibilityLabel(label)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        for (index, option) in options.enumerated() {
            let enabled = isEnabled(option)
            if control.isEnabled(forSegment: index) != enabled {
                control.setEnabled(enabled, forSegment: index)
            }
            if option == selection, control.selectedSegment != index {
                control.selectedSegment = index
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject {
        var parent: InspectorSegments
        init(_ parent: InspectorSegments) { self.parent = parent }

        @objc func selectSegment(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            if parent.options.indices.contains(index) {
                parent.selection = parent.options[index]
            }
        }
    }
}

struct InspectorDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack {
                    configuration.label
                    Spacer(minLength: 4)
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded { configuration.content }
        }
    }
}
