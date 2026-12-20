import AppKit
import SwiftUI

struct RemoteConnectionSheet: View {
    @ObservedObject var workspace: WorkspaceManager
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case ssh = "SSH Server"
        case url = "Server URL"
        var id: String { rawValue }
    }

    @State private var mode: Mode = .ssh
    @State private var sshHost = ""
    @State private var sshRootPath = ""
    @State private var sshPythonPath = ""
    @State private var sshGMTPath = ""
    @State private var sshRemoteInit = ""
    @State private var sshSlurmPartition = ""
    @State private var sshSlurmThreshold = ""
    @State private var showAdvancedSSH = false
    @State private var profiles: [SSHProfile] = []

    @State private var showServerEnv = false
    @State private var serverEnv: ServerEnvironmentStatus?
    @State private var liveGMTPath = ""
    @State private var liveSlurmEnabled = true
    @State private var liveSlurmPartition = ""
    @State private var liveSlurmThreshold = "1"
    @State private var envStatusMessage: String?
    @State private var isUpdatingEnv = false

    @State private var serverURL = ""
    @State private var serverToken = ""
    @State private var isConnecting = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Remote Backend")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let remote = workspace.remoteConnection {
                        connectedBanner(remote)
                        Divider()
                    }

                    Picker("Connection Mode", selection: $mode) {
                        ForEach(Mode.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if mode == .ssh {
                        sshForm
                    } else {
                        urlForm
                    }

                    if let status = statusMessage, isConnecting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }

                    if let err = errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Spacer(minLength: 4)

            HStack {
                Spacer()
                if workspace.remoteConnection != nil {
                    Button("Disconnect", role: .destructive) {
                        dismiss()
                        Task { await workspace.disconnectRemote() }
                    }
                    .disabled(isConnecting)
                }
                Button(isConnecting ? "Connecting…" : "Open in New Window") {
                    Task {
                        isConnecting = true
                        errorMessage = nil
                        statusMessage = mode == .ssh ? "Preparing SSH connection…" : "Connecting to remote server…"
                        defer {
                            isConnecting = false
                            statusMessage = nil
                        }
                        do {
                            if mode == .ssh {
                                let profile = SSHProfile(
                                    host: sshHost,
                                    rootPath: sshRootPath,
                                    pythonPath: sshPythonPath,
                                    gmtPath: sshGMTPath,
                                    remoteInit: sshRemoteInit,
                                    slurmPartition: sshSlurmPartition,
                                    slurmThresholdGB: sshSlurmThreshold
                                )
                                _ = try await AppWorkspaceRegistry.shared.openRemoteSSHWindow(profile: profile) { msg in
                                    statusMessage = msg
                                }
                            } else {
                                _ = try await AppWorkspaceRegistry.shared.openRemoteURLWindow(rawURL: serverURL, token: serverToken)
                            }
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isConnecting || !canSubmit)
            }
        }
        .padding(20)
        .frame(width: 500, height: 490)
        .onAppear {
            profiles = SSHTunnelManager.loadProfiles()
            if let first = profiles.first, sshHost.isEmpty {
                sshHost = first.host
                sshRootPath = first.rootPath
                sshPythonPath = first.pythonPath
                sshGMTPath = first.gmtPath
                sshRemoteInit = first.remoteInit
                sshSlurmPartition = first.slurmPartition
                sshSlurmThreshold = first.slurmThresholdGB
            }
        }
    }

    private var canSubmit: Bool {
        if mode == .ssh {
            return !sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder
    private func connectedBanner(_ remote: RemoteConnectionConfig) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 8, height: 8)
                Text("Connected: \(remote.label)")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
            }
            HStack(spacing: 8) {
                Button("Browse Remote Files…") {
                    dismiss()
                    workspace.showRemoteFileBrowser = true
                }
                .controlSize(.small)

                Button("Open Web UI") {
                    NSWorkspace.shared.open(remote.webURL)
                }
                .controlSize(.small)

                Button(showServerEnv ? "Hide Env" : "Environment…") {
                    showServerEnv.toggle()
                    if showServerEnv {
                        Task { await loadServerEnvironment() }
                    }
                }
                .controlSize(.small)
            }

            if showServerEnv {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    if let env = serverEnv {
                        Text("Python: \(env.python)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text(env.gmtAvailable
                             ? "GMT \(env.gmtVersion): \(env.gmtBin)"
                             : "GMT missing: \(env.gmtError)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(env.gmtAvailable ? Color.secondary : Color.orange)
                            .textSelection(.enabled)
                        Text("Ghostscript: \(env.gsAvailable ? env.gsBin : "Not found")  ·  Slurm: \(env.slurmAvailable ? (env.slurmPartition.isEmpty ? "Available" : env.slurmPartition) : "Not detected")")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }

                    labeledField("GMT Executable", placeholder: "Auto-detect from PATH / Python env", text: $liveGMTPath)
                    Toggle("Enable Slurm offloading", isOn: $liveSlurmEnabled)
                        .font(.caption)
                    HStack(spacing: 8) {
                        labeledField("Slurm Partition", placeholder: "Auto", text: $liveSlurmPartition)
                        labeledField("Threshold (GiB)", placeholder: "1.0", text: $liveSlurmThreshold)
                    }
                    HStack {
                        if let envStatusMessage {
                            Text(envStatusMessage)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(isUpdatingEnv ? "Applying…" : "Apply Env") {
                            Task { await applyServerEnvironment() }
                        }
                        .controlSize(.small)
                        .disabled(isUpdatingEnv)
                    }
                }
            }
        }
        .padding(10)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.green.opacity(0.28), lineWidth: 1))
    }

    private var sshForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Graticule syncs its lightweight Python backend automatically over SSH and runs GMT directly on the remote host.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !profiles.isEmpty {
                Menu("Recent Connections") {
                    ForEach(profiles) { profile in
                        Button(profile.displayLabel) {
                            sshHost = profile.host
                            sshRootPath = profile.rootPath
                            sshPythonPath = profile.pythonPath
                            sshGMTPath = profile.gmtPath
                            sshRemoteInit = profile.remoteInit
                            sshSlurmPartition = profile.slurmPartition
                            sshSlurmThreshold = profile.slurmThresholdGB
                        }
                    }
                }
                .controlSize(.small)
            }

            labeledField("SSH Host", placeholder: "user@host:/path/to/data", text: $sshHost)
            labeledField("Data Directory", placeholder: "/path/to/data (optional if host:path)", text: $sshRootPath)

            DisclosureGroup("Advanced (Environment & Slurm)", isExpanded: $showAdvancedSSH) {
                VStack(alignment: .leading, spacing: 8) {
                    labeledField("Remote Python", placeholder: "Auto-detect env with numpy/xarray/netCDF4", text: $sshPythonPath)
                    labeledField("Remote GMT", placeholder: "Auto-detect from PATH or Python env", text: $sshGMTPath)
                    labeledField("Shell Init Command", placeholder: "Optional, e.g. module load gmt", text: $sshRemoteInit)
                    HStack(spacing: 8) {
                        labeledField("Slurm Partition", placeholder: "Auto-detect default", text: $sshSlurmPartition)
                        labeledField("Threshold (GiB)", placeholder: "1.0 (0 disables)", text: $sshSlurmThreshold)
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption)
        }
    }

    private var urlForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connect to an existing Graticule Web/RPC server started manually (useful for 2FA logins or Slurm compute nodes).")
                .font(.caption)
                .foregroundStyle(.secondary)

            labeledField("Server URL", placeholder: "http://127.0.0.1:8765/?token=...", text: $serverURL)
            labeledField("Token (optional)", placeholder: "Overrides ?token= in URL if provided", text: $serverToken)
        }
    }

    private func loadServerEnvironment() async {
        envStatusMessage = nil
        do {
            let env = try await workspace.rpc.getEnvironment()
            serverEnv = env
            liveGMTPath = env.gmtBin
            liveSlurmEnabled = env.slurmEnabled
            liveSlurmPartition = env.slurmPartition
            liveSlurmThreshold = RegionEntry.formatRegionNumber(env.slurmThresholdGB, maxDecimals: 2)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func applyServerEnvironment() async {
        isUpdatingEnv = true
        envStatusMessage = nil
        errorMessage = nil
        defer { isUpdatingEnv = false }
        let thresh = Double(liveSlurmThreshold.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1.0
        do {
            let env = try await workspace.rpc.updateEnvironment(
                gmtBin: liveGMTPath.trimmingCharacters(in: .whitespacesAndNewlines),
                slurmEnabled: liveSlurmEnabled,
                slurmPartition: liveSlurmPartition.trimmingCharacters(in: .whitespacesAndNewlines),
                slurmThresholdGB: max(0.0, thresh)
            )
            serverEnv = env
            liveGMTPath = env.gmtBin
            liveSlurmEnabled = env.slurmEnabled
            liveSlurmPartition = env.slurmPartition
            liveSlurmThreshold = RegionEntry.formatRegionNumber(env.slurmThresholdGB, maxDecimals: 2)
            envStatusMessage = env.gmtAvailable ? "Updated" : "GMT still missing"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func labeledField(_ label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }
}
