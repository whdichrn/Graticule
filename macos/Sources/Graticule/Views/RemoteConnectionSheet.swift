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
    @State private var sshComputePrefix = ""
    @State private var showAdvancedSSH = false
    @State private var profiles: [SSHProfile] = []

    @State private var serverURL = ""
    @State private var serverToken = ""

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

            if let status = workspace.remoteStatusMessage, workspace.isConnectingRemote {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            if let err = workspace.remoteConnectError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            HStack {
                Spacer()
                if workspace.remoteConnection != nil {
                    Button("Disconnect", role: .destructive) {
                        Task { await workspace.disconnectRemote() }
                    }
                    .disabled(workspace.isConnectingRemote)
                }
                Button(workspace.isConnectingRemote ? "Connecting…" : "Connect") {
                    Task {
                        let ok: Bool
                        if mode == .ssh {
                            let profile = SSHProfile(
                                host: sshHost,
                                rootPath: sshRootPath,
                                pythonPath: sshPythonPath,
                                computePrefix: sshComputePrefix
                            )
                            ok = await workspace.connectSSH(profile: profile)
                        } else {
                            ok = await workspace.connectRemoteURL(rawURL: serverURL, token: serverToken)
                        }
                        if ok {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(workspace.isConnectingRemote || !canSubmit)
            }
        }
        .padding(20)
        .frame(width: 480, height: 420)
        .onAppear {
            profiles = SSHTunnelManager.loadProfiles()
            if let first = profiles.first, sshHost.isEmpty {
                sshHost = first.host
                sshRootPath = first.rootPath
                sshPythonPath = first.pythonPath
                sshComputePrefix = first.computePrefix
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
                            sshComputePrefix = profile.computePrefix
                        }
                    }
                }
                .controlSize(.small)
            }

            labeledField("SSH Host", placeholder: "sgg or user@host:/data/models", text: $sshHost)
            labeledField("Data Directory", placeholder: "~/Workspace/data/models (optional if host:path)", text: $sshRootPath)

            DisclosureGroup("Advanced (Python / HPC Compute Node)", isExpanded: $showAdvancedSSH) {
                VStack(alignment: .leading, spacing: 8) {
                    labeledField("Remote Python", placeholder: "Auto-detect env with numpy/xarray/netCDF4", text: $sshPythonPath)
                    labeledField("Compute Prefix", placeholder: "Optional, e.g. srun --pty", text: $sshComputePrefix)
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
