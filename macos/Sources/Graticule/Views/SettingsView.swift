import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var environment: BackendEnvironment

    @State private var associations: [FileAssociationManager.AssociationStatus] = []
    @State private var registrationError: String?
    @State private var isRegistering = false
    @State private var isTestingBackend = false
    @State private var cliStatus = CommandLineInstaller.status()
    @State private var cliMessage: String?
    @State private var cliError: String?

    init(workspace: WorkspaceManager) {
        self.workspace = workspace
        self.environment = workspace.environment
    }

    var body: some View {
        TabView {
            generalTab
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            environmentTab
                .tabItem {
                    Label("Environment", systemImage: "terminal")
                }

            fileTypesTab
                .tabItem {
                    Label("File Types", systemImage: "doc.badge.gearshape")
                }
        }
        .frame(width: 580, height: 460)
    }

    private var generalTab: some View {
        Form {
            Section("Datasets and Regions") {
                Picker("When opening a dataset", selection: $environment.datasetOpenBehavior) {
                    ForEach(DatasetOpenBehavior.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                Text(openBehaviorHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("When closing last remote window", selection: $environment.remoteCloseBehavior) {
                    ForEach(RemoteCloseBehavior.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                Picker("Open selected region in", selection: $environment.boxSelectOpensNewWorkspace) {
                    Text(WorkspaceDestination.preferred.currentTitle).tag(false)
                    Text(WorkspaceDestination.preferred.newTitle).tag(true)
                }
                .pickerStyle(.segmented)
                Text("Hold Command while dragging to open the region in a new \(WorkspaceDestination.preferred.noun). Hold Option while dragging for exact unsnapped bounds.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Maps") {
                Toggle("Use fast previews for large grids", isOn: $environment.defaultPreviewLOD)
                Stepper(value: $environment.defaultPreviewDPI, in: 72...300, step: 25) {
                    HStack {
                        Text("Preview resolution")
                        Spacer()
                        Text("\(environment.defaultPreviewDPI) dpi")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle("Show GMT-China border options", isOn: $environment.enableCNBorders)
                if environment.enableCNBorders {
                    Text("Install or update the border dataset in Environment.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var openBehaviorHint: String {
        switch environment.datasetOpenBehavior {
        case .smart: return "Plot automatically when exactly one variable can be plotted. Otherwise, show Info."
        case .inspectOnly: return "Show metadata first. Double-click a variable in the sidebar to plot it."
        case .alwaysPlot: return "Plot the first available variable in each dataset."
        }
    }

    private var environmentTab: some View {
        Form {
            Section {
                HStack {
                    if isTestingBackend {
                        ProgressView().controlSize(.small)
                        Text("Testing backend…")
                    } else if workspace.backendError != nil {
                        Label("Backend needs attention", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    } else if let info = workspace.serverInfo {
                        Label("GMT \(info.gmtVersion) ready", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Label("Backend idle", systemImage: "circle")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Restart & Test") {
                        isTestingBackend = true
                        Task {
                            await workspace.restartBackend()
                            isTestingBackend = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isTestingBackend)
                }
                if let error = workspace.backendError, !isTestingBackend {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if let info = workspace.serverInfo {
                    DisclosureGroup("Active Paths") {
                        activePath("Python", info.python)
                        activePath("GMT", info.gmtBin)
                        activePath("Ghostscript", info.gsBin ?? "Not found")
                    }
                    .disclosureGroupStyle(InspectorDisclosureStyle())
                }
            }

            Section {
                pathRow("Python", text: $environment.pythonPathOverride)
                pathRow("GMT 6", text: $environment.gmtPathOverride)
                pathRow("Source root", text: $environment.sourceRootOverride, chooseDirectory: true)
                    .help("Folder containing the graticule Python package")
                if environment.enableCNBorders {
                    pathRow("CN-border", text: $environment.cnBorderDirOverride, chooseDirectory: true)
                        .help(workspace.cnBorderStatus?.defaultDir ?? "~/.gmt/china-geospatial-data")
                }
                HStack {
                    Text("Leave paths empty for automatic detection. Restart to apply changes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Reset Paths") { environment.resetOverridesToAutoDetect() }
                        .disabled([environment.pythonPathOverride, environment.gmtPathOverride,
                                   environment.sourceRootOverride, environment.cnBorderDirOverride].allSatisfy(\.isEmpty))
                }
            } header: {
                Text("Path Overrides")
            } footer: {
                Text("Requires Python 3.9+ with NumPy, xarray and netCDF4, GMT 6 and Ghostscript.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if environment.enableCNBorders {
                Section("GMT-China CN-border Dataset") {
                    HStack {
                        if let status = workspace.cnBorderStatus, status.installed {
                            Label("Installed (\(status.laPath != nil ? "La + L1" : "L1"))", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            Label("Not installed", systemImage: "exclamationmark.circle")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            Task { await workspace.downloadCNBorder() }
                        } label: {
                            if workspace.isDownloadingCNBorder {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Download or Update")
                            }
                        }
                        .disabled(workspace.isDownloadingCNBorder)

                        Button("Import ZIP…") {
                            Task { await workspace.importCNBorderZip() }
                        }
                        .disabled(workspace.isDownloadingCNBorder)
                    }
                    if let err = workspace.cnBorderError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }

            Section("Command Line Tool") {
                HStack {
                    if cliStatus.installedPath != nil {
                        Label(
                            cliStatus.pointsToCurrentBundle ? "Installed" : "Installed (other location)",
                            systemImage: cliStatus.pointsToCurrentBundle ? "checkmark.circle.fill" : "exclamationmark.circle"
                        )
                        .foregroundStyle(cliStatus.pointsToCurrentBundle ? .green : .orange)
                        Spacer()
                        Button("Uninstall") {
                            do {
                                let removed = try CommandLineInstaller.uninstall()
                                cliError = nil
                                cliMessage = removed.isEmpty ? "No app-managed symlink found to remove." : "Removed \(removed.joined(separator: ", "))."
                            } catch {
                                cliError = error.localizedDescription
                            }
                            cliStatus = CommandLineInstaller.status()
                        }
                        Button("Reinstall") {
                            installCLI()
                        }
                    } else {
                        Label("Not installed", systemImage: "terminal")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Install 'graticule'") {
                            installCLI()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                if let path = cliStatus.installedPath {
                    Text(path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let cliMessage {
                    Text(cliMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let cliError {
                    Text(cliError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

        }
        .formStyle(.grouped)
        .onAppear { cliStatus = CommandLineInstaller.status() }
    }

    private func installCLI() {
        do {
            let path = try CommandLineInstaller.install()
            cliError = nil
            cliMessage = path.contains("/.local/bin/")
                ? "Installed. Make sure ~/.local/bin is on your PATH."
                : "Installed successfully."
        } catch {
            cliMessage = nil
            cliError = error.localizedDescription
        }
        cliStatus = CommandLineInstaller.status()
    }

    private func activePath(_ title: String, _ path: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text(path)
                .font(.callout.monospaced())
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private var fileTypesTab: some View {
        Form {
            Section("Default Application") {
                ForEach(associations) { item in
                    HStack {
                        Text(".\(item.ext)").monospaced()
                        Spacer()
                        Text(item.currentAppName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if item.isDefault {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .accessibilityLabel("Graticule is the default")
                        }
                    }
                    .help([item.utiIdentifier, item.currentAppURL?.path].compactMap { $0 }.joined(separator: "\n"))
                }
            }
            Section {
                HStack {
                    let count = associations.filter(\.isDefault).count
                    Text("This copy is the default for \(count) of \(associations.count) types.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") { refreshAssociations() }
                    Button("Set as Default for All") {
                        isRegistering = true
                        registrationError = nil
                        Task {
                            defer {
                                refreshAssociations()
                                isRegistering = false
                            }
                            do {
                                _ = try await FileAssociationManager.registerAsDefaultForAll()
                            } catch {
                                registrationError = error.localizedDescription
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(count == associations.count)
                }
                .disabled(isRegistering)
                if isRegistering { ProgressView().controlSize(.small) }
                if let registrationError { Text(registrationError).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
        .onAppear { refreshAssociations() }
    }

    private func pathRow(_ title: String, text: Binding<String>, chooseDirectory: Bool = false) -> some View {
        HStack {
            Text(title)
                .frame(width: 85, alignment: .leading)
            TextField(title, text: text, prompt: Text("Automatic"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .frame(minWidth: 0, maxWidth: .infinity)
                .help(text.wrappedValue.isEmpty ? "Automatically detected" : text.wrappedValue)
            Button("Browse…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = !chooseDirectory
                panel.canChooseDirectories = chooseDirectory
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url {
                    text.wrappedValue = url.path
                }
            }
        }
    }

    private func refreshAssociations() {
        associations = FileAssociationManager.currentAssociations()
    }
}
