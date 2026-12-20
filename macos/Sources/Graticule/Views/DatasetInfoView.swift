import AppKit
import SwiftUI

struct DatasetInfoView: View {
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var session: PlotSession

    private var target: InspectTarget? {
        if let inspected = session.inspectedTarget { return inspected }
        guard let path = session.datasetPath ?? workspace.datasets.first?.filePath else { return nil }
        if let name = session.variableName { return .variable(datasetPath: path, variableName: name) }
        return .dataset(path)
    }

    var body: some View {
        if let target, let dataset = workspace.dataset(for: target.datasetPath) {
            let variable = workspace.variable(named: target.variableName, inDataset: dataset.filePath)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let variable {
                        variableSummary(variable, in: dataset)
                    } else if let group = target.groupPath, let plottable = target.isPlotableGroup {
                        let members = dataset.variables.filter { $0.groupPath == group && $0.isPlottable == plottable }
                        heading(group.isEmpty ? (plottable ? "Plottable Variables" : "Coordinates & Other") : group)
                        fileLink(dataset)
                        variableList(members, dataset: dataset)
                    } else {
                        fileSummary(dataset)
                    }
                    if let path = session.datasetPath, let name = session.variableName,
                       target != .variable(datasetPath: path, variableName: name) {
                        Button("Show Active Variable") {
                            workspace.inspectVariable(datasetPath: path, varName: name, inSession: session.id)
                        }
                        .buttonStyle(.link)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(target)
            .disclosureGroupStyle(InspectorDisclosureStyle())
            .controlSize(.small)
        } else {
            AdaptiveEmptyState("No Dataset", systemImage: "info.circle",
                               description: "Open a file to inspect its dimensions, variables and attributes.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func heading(_ value: String) -> some View {
        Text(value)
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func formatAttributeText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\r\\n", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
    }

    private func text(_ value: String) -> some View {
        Text(value)
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func field(_ key: String, _ value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(key).foregroundStyle(.secondary).fixedSize()
                Spacer(minLength: 0)
                text(value).fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(key).foregroundStyle(.secondary)
                text(value)
            }
        }
        .font(.callout)
    }

    private func section<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.subheadline.weight(.semibold))
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func cdlButton(_ dataset: DatasetMeta) -> some View {
        Button("CDL") {
            workspace.openStructureSheet(datasetPath: dataset.filePath, inSession: session.id)
        }
        .help("View and filter the dataset structure")
    }

    private func fileLink(_ dataset: DatasetMeta) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button("Show Dataset") {
                    workspace.inspectDataset(path: dataset.filePath, inSession: session.id)
                }
                .buttonStyle(.link)
                Spacer()
                cdlButton(dataset)
            }
            text(dataset.filePath).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func fileSummary(_ dataset: DatasetMeta) -> some View {
        let groups = Dictionary(grouping: dataset.variables, by: \.groupPath)
        let count = dataset.plotableVariables.count
        VStack(alignment: .leading, spacing: 6) {
            heading(dataset.fileName)
            text(dataset.filePath).foregroundStyle(.secondary)
            HStack {
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(dataset.filePath, forType: .string)
                }
                Button("Reveal") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dataset.filePath)])
                }
                .help("Reveal in Finder")
                Spacer()
                cdlButton(dataset)
            }
        }
        if let title = dataset.globalAttrs.first(where: { $0.key == "title" })?.value, !title.isEmpty {
            text(formatAttributeText(title))
        }
        section("Dataset") {
            field("Variables", count == dataset.variables.count ? "\(count) plottable" : "\(count) of \(dataset.variables.count) plottable")
            if groups.keys.contains(where: { !$0.isEmpty }) {
                Divider()
                ForEach(groups.keys.sorted(), id: \.self) { path in
                    let members = groups[path] ?? []
                    let plottable = members.contains(where: \.isPlottable)
                    Button {
                        workspace.inspectGroup(datasetPath: dataset.filePath, isPlotable: plottable,
                                               groupPath: path, inSession: session.id)
                    } label: {
                        HStack {
                            Text(path.isEmpty ? "/" : path).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Text("\(members.filter { $0.isPlottable == plottable }.count)")
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .foregroundStyle(Color.accentColor)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        if !dataset.dimensions.isEmpty {
            section("Dimensions (\(dataset.dimensions.count))") {
                ForEach(dataset.dimensions.keys.sorted(), id: \.self) { dim in
                    field(dim, "\(dataset.dimensions[dim] ?? 0)")
                }
            }
        }
        attributes(dataset.globalAttrs, label: "Global Attributes")
        DisclosureGroup("Variables (\(dataset.variables.count))") {
            variableList(dataset.variables, dataset: dataset)
        }
    }

    @ViewBuilder
    private func variableSummary(_ variable: VarMeta, in dataset: DatasetMeta) -> some View {
        let plotted = session.datasetPath == dataset.filePath && session.variableName == variable.name
        VStack(alignment: .leading, spacing: 6) {
            heading(variable.name)
            if variable.displayTitle != variable.name {
                text(variable.displayTitle).foregroundStyle(.secondary)
            }
            if variable.isPlottable {
                HStack {
                    if plotted {
                        Label("Plotted", systemImage: "checkmark").foregroundStyle(.secondary)
                    } else {
                        Button("Plot") { plot(variable, dataset: dataset) }
                            .buttonStyle(.borderedProminent)
                    }
                    Button(WorkspaceDestination.preferred.newTitle) { plot(variable, dataset: dataset, newWorkspace: true) }
                }
            } else if !variable.unsupportedReason.isEmpty {
                text(variable.unsupportedReason).foregroundStyle(.orange)
            }
        }

        section(variable.isTrack ? "Along-track observations" : (variable.isPlottable ? "Grid" : "Variable")) {
            field("Type", variable.dtype)
            if !variable.units.isEmpty { field("Units", variable.units) }
            ForEach(Array(variable.dimensions.enumerated()), id: \.offset) { i, name in
                if variable.shape.indices.contains(i) { field(name, "\(variable.shape[i])") }
            }
            if let x = variable.xDim, let y = variable.yDim {
                Divider()
                field(variable.isGeographic ? "Longitude" : "X", x)
                field(variable.isGeographic ? "Latitude" : "Y", y)
            }
            if let range = variable.vRange, range.count == 2 {
                let lo = RegionEntry.formatRegionNumber(range[0], maxDecimals: 6)
                let hi = RegionEntry.formatRegionNumber(range[1], maxDecimals: 6)
                field("Metadata range", "\(lo) – \(hi)")
            }
        }
        if let x = variable.xRange, x.count == 2, let y = variable.yRange, y.count == 2 {
            section("Map extent") {
                let x0 = RegionEntry.formatRegionNumber(x[0], maxDecimals: 4)
                let x1 = RegionEntry.formatRegionNumber(x[1], maxDecimals: 4)
                let y0 = RegionEntry.formatRegionNumber(y[0], maxDecimals: 4)
                let y1 = RegionEntry.formatRegionNumber(y[1], maxDecimals: 4)
                field(variable.isGeographic ? "Longitude" : "X", "\(x0) – \(x1)")
                field(variable.isGeographic ? "Latitude" : "Y", "\(y0) – \(y1)")
            }
        }
        if let comment = variable.attrs.first(where: { $0.key == "comment" })?.value, !comment.isEmpty {
            text(formatAttributeText(comment))
        }
        if !variable.flagValues.isEmpty {
            section("Flag definitions") {
                ForEach(Array(variable.flagValues.enumerated()), id: \.offset) { i, value in
                    let meaning = variable.flagMeanings.indices.contains(i) ? variable.flagMeanings[i] : "—"
                    field(String(format: "%.8g", value), meaning.replacingOccurrences(of: "_", with: " "))
                }
            }
        }
        attributes(variable.attrs, label: "Variable Attributes")
        Divider()
        fileLink(dataset)
    }

    private func plot(_ variable: VarMeta, dataset: DatasetMeta, newWorkspace: Bool = false) {
        Task {
            await workspace.selectVariable(datasetPath: dataset.filePath, varName: variable.name,
                                           inSession: session.id, openInNewWorkspace: newWorkspace)
        }
    }

    private func variableList(_ variables: [VarMeta], dataset: DatasetMeta) -> some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(variables) { item in
                Divider()
                HStack {
                    Button {
                        workspace.inspectVariable(datasetPath: dataset.filePath, varName: item.name, inSession: session.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).font(.callout.weight(.medium))
                            Text([item.dtype, item.shapeSummary, item.units].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if item.isPlottable {
                        Button("Plot") { plot(item, dataset: dataset) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func attributes(_ attrs: [KeyValueAttr], label: String) -> some View {
        if !attrs.isEmpty {
            DisclosureGroup("\(label) (\(attrs.count))") {
                ForEach(attrs) { attr in
                    Divider()
                    field(attr.key, formatAttributeText(attr.value))
                }
            }
        }
    }
}
