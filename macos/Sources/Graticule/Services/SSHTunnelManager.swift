import CryptoKit
import Darwin
import Foundation

enum SSHTunnelError: LocalizedError, Sendable {
    case missingSourceRoot
    case invalidHost(String)
    case syncFailed(String)
    case pythonNotFound(String)
    case launchFailed(String)
    case tunnelFailed(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .missingSourceRoot:
            return "Could not locate local graticule Python source directory to sync."
        case .invalidHost(let raw):
            return "Invalid SSH target: \(raw)"
        case .syncFailed(let detail):
            return "Failed to sync backend to remote host: \(detail)"
        case .pythonNotFound(let detail):
            return "No Python environment with numpy, xarray, and netCDF4 found on remote host. \(detail)"
        case .launchFailed(let detail):
            return "Failed to start remote Graticule backend: \(detail)"
        case .tunnelFailed(let detail):
            return "SSH port forwarding failed: \(detail)"
        case .timeout(let detail):
            return "Timed out waiting for remote backend: \(detail)"
        }
    }
}

private final class LockedProcessPair: @unchecked Sendable {
    private let lock = NSLock()
    private var serverProcess: Process?
    private var tunnelProcess: Process?

    func setServer(_ proc: Process?) {
        lock.lock()
        serverProcess = proc
        lock.unlock()
    }

    func setTunnel(_ proc: Process?) {
        lock.lock()
        tunnelProcess = proc
        lock.unlock()
    }

    func terminateAll() {
        lock.lock()
        let srv = serverProcess
        let tun = tunnelProcess
        serverProcess = nil
        tunnelProcess = nil
        lock.unlock()

        if let tun, tun.isRunning { tun.terminate() }
        if let srv, srv.isRunning { srv.terminate() }
    }
}

private final class ByteBufferBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var rawData = Data()

    func appendLine(_ line: String) {
        lock.lock()
        lines.append(line)
        if lines.count > 80 {
            lines.removeFirst(lines.count - 80)
        }
        lock.unlock()
    }

    func appendRaw(_ data: Data) {
        lock.lock()
        rawData.append(data)
        lock.unlock()
    }

    var tailText: String {
        lock.lock()
        let text = lines.suffix(12).joined(separator: "\n")
        lock.unlock()
        return text
    }

    var utf8Text: String {
        lock.lock()
        let text = String(decoding: rawData, as: UTF8.self)
        lock.unlock()
        return text
    }
}

private struct ReadyPayload: Decodable, Sendable {
    let host: String
    let port: Int
    let token: String?
    let rootDir: String
    let pid: Int

    enum CodingKeys: String, CodingKey {
        case host
        case port
        case token
        case rootDir = "root_dir"
        case pid
    }
}

private final class ReadyWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var pending = Data()
    private let continuation: CheckedContinuation<ReadyPayload, Error>

    init(_ continuation: CheckedContinuation<ReadyPayload, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<ReadyPayload, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        continuation.resume(with: result)
    }

    func consumeLines(from chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(chunk)
        var lines: [String] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            var lineSlice = pending[pending.startIndex..<nl]
            if lineSlice.last == 0x0D { lineSlice = lineSlice.dropLast() }
            lines.append(String(decoding: lineSlice, as: UTF8.self))
            pending.removeSubrange(pending.startIndex...nl)
        }
        return lines
    }
}

@MainActor
final class SSHTunnelManager: ObservableObject {
    private let processes = LockedProcessPair()
    private var activeHost: String?
    private var activeRemotePID: Int?
    private var stdoutReadHandle: FileHandle?
    private var stderrReadHandle: FileHandle?
    private var tunnelStderrHandle: FileHandle?

    private static let profilesKey = "graticule.sshProfiles"

    static func loadProfiles() -> [SSHProfile] {
        guard let data = UserDefaults.standard.data(forKey: profilesKey),
              let decoded = try? JSONDecoder().decode([SSHProfile].self, from: data) else {
            return []
        }
        return decoded
    }

    static func saveProfile(_ profile: SSHProfile) {
        var list = loadProfiles()
        list.removeAll { $0.id == profile.id }
        list.insert(profile, at: 0)
        if list.count > 8 {
            list = Array(list.prefix(8))
        }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: profilesKey)
        }
    }

    static func parseHostAndPath(_ rawHost: String, rootPath: String) -> (host: String, root: String) {
        let trimmedHost = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRoot = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRoot.isEmpty {
            return (trimmedHost, trimmedRoot)
        }
        // Parse shorthand like "user@host:/path/to/data" or "host:/data".
        if let colon = trimmedHost.firstIndex(of: ":"),
           colon != trimmedHost.startIndex,
           !trimmedHost.contains("://") {
            let hostPart = String(trimmedHost[..<colon]).trimmingCharacters(in: .whitespaces)
            let pathPart = String(trimmedHost[trimmedHost.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !hostPart.isEmpty, !pathPart.isEmpty {
                return (hostPart, pathPart)
            }
        }
        return (trimmedHost, "~")
    }

    nonisolated static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated static func remotePathExpr(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" {
            return "\"$HOME\""
        }
        if trimmed.hasPrefix("~/") {
            let rest = String(trimmed.dropFirst(2))
            let escaped = rest
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "$", with: "\\$")
                .replacingOccurrences(of: "`", with: "\\`")
            return "\"$HOME/\(escaped)\""
        }
        return shellQuote(trimmed)
    }

    nonisolated static func findFreeLocalPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SSHTunnelError.tunnelFailed("Unable to allocate local socket.")
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            throw SSHTunnelError.tunnelFailed("Unable to bind ephemeral port.")
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len)
            }
        }
        guard nameRes == 0 else {
            throw SSHTunnelError.tunnelFailed("Unable to read assigned port.")
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    nonisolated func terminateImmediately() {
        processes.terminateAll()
    }

    func disconnect() async {
        let host = activeHost
        let pid = activeRemotePID
        activeHost = nil
        activeRemotePID = nil

        stdoutReadHandle?.readabilityHandler = nil
        stderrReadHandle?.readabilityHandler = nil
        tunnelStderrHandle?.readabilityHandler = nil
        stdoutReadHandle = nil
        stderrReadHandle = nil
        tunnelStderrHandle = nil

        processes.terminateAll()

        if let host, let pid {
            await Task.detached(priority: .utility) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                proc.arguments = [
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=5",
                    host,
                    "kill -TERM \(pid) 2>/dev/null || true"
                ]
                proc.standardOutput = Pipe()
                proc.standardError = Pipe()
                try? proc.run()
                proc.waitUntilExit()
            }.value
        }
    }

    func connect(
        profile: SSHProfile,
        sourceRoot: String,
        onProgress: @escaping @MainActor (String) -> Void
    ) async throws -> RemoteConnectionConfig {
        let (host, rootPath) = Self.parseHostAndPath(profile.host, rootPath: profile.rootPath)
        guard !host.isEmpty else {
            throw SSHTunnelError.invalidHost(profile.host)
        }
        let graticuleDir = URL(fileURLWithPath: sourceRoot).appendingPathComponent("graticule")
        guard FileManager.default.fileExists(atPath: graticuleDir.path) else {
            throw SSHTunnelError.missingSourceRoot
        }

        await disconnect()

        onProgress("Checking remote backend cache on \(host)…")
        let localHash = Self.computeBackendHash(sourceRoot: sourceRoot)
        let manifest = await Self.probeRemoteManifest(host: host)
        var didSync = false
        if manifest.sha256 != localHash {
            onProgress("Syncing backend to \(host)…")
            try await Self.syncBackend(host: host, sourceRoot: sourceRoot)
            didSync = true
        }

        let remoteInit = profile.remoteInit.trimmingCharacters(in: .whitespacesAndNewlines)
        let remotePython: String
        let customPy = profile.pythonPath.trimmingCharacters(in: .whitespacesAndNewlines)
        var didProbePy = false
        if !customPy.isEmpty {
            remotePython = customPy
        } else if let cachedPy = manifest.python, !cachedPy.isEmpty,
                  await Self.checkRemotePython(host: host, pythonPath: cachedPy) {
            remotePython = cachedPy
        } else {
            onProgress("Detecting Python & GMT on \(host)…")
            remotePython = try await Self.detectRemotePython(host: host, remoteInit: remoteInit)
            didProbePy = true
        }

        if didSync || didProbePy || manifest.sha256 != localHash || manifest.python != remotePython {
            await Self.writeRemoteManifest(host: host, sha256: localHash, pythonPath: remotePython)
        }

        onProgress("Starting Graticule backend on \(host)…")
        let computePrefix = profile.computePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let ready = try await startRemoteServer(
            host: host,
            rootPath: rootPath,
            pythonPath: remotePython,
            computePrefix: computePrefix,
            gmtPath: profile.gmtPath.trimmingCharacters(in: .whitespacesAndNewlines),
            remoteInit: remoteInit,
            slurmPartition: profile.slurmPartition.trimmingCharacters(in: .whitespacesAndNewlines),
            slurmThresholdGB: profile.slurmThresholdGB.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        let localPort = try Self.findFreeLocalPort()
        onProgress("Opening SSH tunnel on 127.0.0.1:\(localPort)…")
        let targetHost = (ready.host == "0.0.0.0" || ready.host == "::") ? "127.0.0.1" : ready.host
        try startTunnel(host: host, localPort: localPort, remoteHost: targetHost, remotePort: ready.port)

        guard let baseURL = URL(string: "http://127.0.0.1:\(localPort)") else {
            await disconnect()
            throw SSHTunnelError.tunnelFailed("Invalid local tunnel URL.")
        }
        let webURL: URL = {
            if let token = ready.token, !token.isEmpty,
               let full = URL(string: "http://127.0.0.1:\(localPort)/?token=\(token)") {
                return full
            }
            return baseURL
        }()

        onProgress("Verifying remote server…")
        try await Self.waitForBootstrap(baseURL: baseURL, token: ready.token, timeoutSec: 15.0)

        activeHost = host
        activeRemotePID = ready.pid
        let savedProfile = SSHProfile(
            host: host,
            rootPath: rootPath,
            pythonPath: customPy,
            computePrefix: computePrefix
        )
        Self.saveProfile(savedProfile)

        return RemoteConnectionConfig(
            baseURL: baseURL,
            token: ready.token,
            label: "\(host):\(rootPath)",
            rootDir: ready.rootDir,
            webURL: webURL,
            isSSHManaged: true,
            sshHost: host,
            remotePID: ready.pid
        )
    }

    private struct RemoteManifest: Decodable, Sendable {
        let sha256: String?
        let python: String?
    }

    nonisolated static func computeBackendHash(sourceRoot: String) -> String {
        let pkgURL = URL(fileURLWithPath: sourceRoot).appendingPathComponent("graticule", isDirectory: true)
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: pkgURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return ""
        }
        var items: [(rel: String, url: URL)] = []
        let basePath = pkgURL.path.hasSuffix("/") ? pkgURL.path : "\(pkgURL.path)/"
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            if name == "__pycache__" {
                enumerator.skipDescendants()
                continue
            }
            if name.hasSuffix(".pyc") || name == ".DS_Store" {
                continue
            }
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                  vals.isRegularFile == true else {
                continue
            }
            let fullPath = fileURL.path
            guard fullPath.hasPrefix(basePath) else { continue }
            items.append((String(fullPath.dropFirst(basePath.count)), fileURL))
        }
        items.sort { $0.rel < $1.rel }
        var hasher = SHA256()
        for item in items {
            hasher.update(data: Data(item.rel.utf8))
            hasher.update(data: Data([0]))
            if let data = try? Data(contentsOf: item.url) {
                hasher.update(data: data)
            }
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func probeRemoteManifest(host: String) async -> RemoteManifest {
        await Task.detached(priority: .userInitiated) {
            let script = """
            mf="$HOME/.cache/graticule-remote/.manifest.json"
            srv="$HOME/.cache/graticule-remote/graticule/web/server.py"
            if [ ! -f "$mf" ] || [ ! -f "$srv" ]; then
              echo "{}"
              exit 0
            fi
            cat "$mf"
            """
            let ssh = Process()
            ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            ssh.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, "sh -s"]
            let inPipe = Pipe()
            let outPipe = Pipe()
            ssh.standardInput = inPipe
            ssh.standardOutput = outPipe
            ssh.standardError = Pipe()
            guard (try? ssh.run()) != nil else { return RemoteManifest(sha256: nil, python: nil) }
            try? inPipe.fileHandleForWriting.write(contentsOf: Data(script.utf8))
            try? inPipe.fileHandleForWriting.close()
            ssh.waitUntilExit()
            guard ssh.terminationStatus == 0 else { return RemoteManifest(sha256: nil, python: nil) }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            return (try? JSONDecoder().decode(RemoteManifest.self, from: data)) ?? RemoteManifest(sha256: nil, python: nil)
        }.value
    }

    private nonisolated static func checkRemotePython(host: String, pythonPath: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let q = shellQuote(pythonPath)
            let ssh = Process()
            ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            ssh.arguments = [
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=10",
                host,
                "[ -x \(q) ] && \(q) -B -c \"import numpy, xarray, netCDF4\" >/dev/null 2>&1"
            ]
            ssh.standardOutput = Pipe()
            ssh.standardError = Pipe()
            guard (try? ssh.run()) != nil else { return false }
            ssh.waitUntilExit()
            return ssh.terminationStatus == 0
        }.value
    }

    private nonisolated static func writeRemoteManifest(host: String, sha256: String, pythonPath: String) async {
        await Task.detached(priority: .utility) {
            let payload: [String: String] = ["sha256": sha256, "python": pythonPath]
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
            let ssh = Process()
            ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            ssh.arguments = [
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=10",
                host,
                "mkdir -p \"$HOME/.cache/graticule-remote\" && cat > \"$HOME/.cache/graticule-remote/.manifest.json\""
            ]
            let inPipe = Pipe()
            ssh.standardInput = inPipe
            ssh.standardOutput = Pipe()
            ssh.standardError = Pipe()
            guard (try? ssh.run()) != nil else { return }
            try? inPipe.fileHandleForWriting.write(contentsOf: data)
            try? inPipe.fileHandleForWriting.close()
            ssh.waitUntilExit()
        }.value
    }

    private nonisolated static func syncBackend(host: String, sourceRoot: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            var tarEnv = ProcessInfo.processInfo.environment
            tarEnv["COPYFILE_DISABLE"] = "1"
            tar.environment = tarEnv
            tar.arguments = [
                "-cf", "-",
                "--exclude=__pycache__",
                "--exclude=*.pyc",
                "--exclude=.DS_Store",
                "-C", sourceRoot,
                "graticule"
            ]

            let ssh = Process()
            ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            ssh.arguments = [
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=12",
                host,
                "mkdir -p \"$HOME/.cache/graticule-remote\" && rm -rf \"$HOME/.cache/graticule-remote/graticule\" && tar -xf - -C \"$HOME/.cache/graticule-remote\""
            ]

            let dataPipe = Pipe()
            let tarErr = Pipe()
            let sshErr = Pipe()
            tar.standardOutput = dataPipe
            tar.standardError = tarErr
            ssh.standardInput = dataPipe
            ssh.standardOutput = Pipe()
            ssh.standardError = sshErr

            try tar.run()
            try ssh.run()
            // Close parent's write handle so ssh sees EOF when tar finishes.
            try? dataPipe.fileHandleForWriting.close()

            tar.waitUntilExit()
            ssh.waitUntilExit()

            let sshErrText = String(decoding: sshErr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let tarErrText = String(decoding: tarErr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if tar.terminationStatus != 0 {
                throw SSHTunnelError.syncFailed(tarErrText.isEmpty ? "tar exited with \(tar.terminationStatus)" : tarErrText)
            }
            if ssh.terminationStatus != 0 {
                throw SSHTunnelError.syncFailed(sshErrText.isEmpty ? "ssh exited with \(ssh.terminationStatus)" : sshErrText)
            }
        }.value
    }

    private nonisolated static func detectRemotePython(host: String, remoteInit: String = "") async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let probeScript = """
            best_any=""
            seen=""
            check_py() {
              py="$1"
              [ -n "$py" ] && [ -x "$py" ] || return 0
              case " $seen " in *" $py "*) return 0 ;; esac
              seen="$seen $py"
              if "$py" -B -c "import numpy, xarray, netCDF4" >/dev/null 2>&1; then
                dir="$(dirname "$py")"
                if [ -x "$dir/gmt" ]; then
                  echo "$py"
                  exit 0
                fi
                if [ -z "$best_any" ]; then
                  best_any="$py"
                fi
              fi
            }

            if [ -n "${CONDA_PREFIX:-}" ]; then
              check_py "$CONDA_PREFIX/bin/python"
            fi
            for py in $(sh -lc 'command -v python3 2>/dev/null; command -v python 2>/dev/null' 2>/dev/null); do
              check_py "$py"
            done
            if command -v conda >/dev/null 2>&1; then
              cbase="$(conda info --base 2>/dev/null || true)"
              if [ -n "$cbase" ]; then
                for py in "$cbase"/envs/*/bin/python; do
                  check_py "$py"
                done
              fi
            fi
            for py in \
              "$HOME"/micromamba/envs/*/bin/python \
              "$HOME"/miniforge3/envs/*/bin/python \
              "$HOME"/miniconda3/envs/*/bin/python \
              "$HOME"/anaconda3/envs/*/bin/python \
              "$HOME"/mambaforge/envs/*/bin/python
            do
              check_py "$py"
            done
            if [ -n "$best_any" ]; then
              echo "$best_any"
              exit 0
            fi
            exit 42
            """

            let initTrimmed = remoteInit.trimmingCharacters(in: .whitespacesAndNewlines)
            let remoteShell = initTrimmed.isEmpty ? "sh -s" : "bash -lc \(shellQuote(initTrimmed + " && sh -s"))"
            let ssh = Process()
            ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            ssh.arguments = [
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=12",
                host,
                remoteShell
            ]
            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            ssh.standardInput = inPipe
            ssh.standardOutput = outPipe
            ssh.standardError = errPipe

            try ssh.run()
            if let data = probeScript.data(using: .utf8) {
                try? inPipe.fileHandleForWriting.write(contentsOf: data)
            }
            try? inPipe.fileHandleForWriting.close()
            ssh.waitUntilExit()

            let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if ssh.terminationStatus == 0, let first = stdout.split(separator: "\n").last {
                let candidate = String(first).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    return candidate
                }
            }
            if ssh.terminationStatus == 42 {
                throw SSHTunnelError.pythonNotFound("Expand Advanced (Environment & Slurm) to set Remote Python or a Shell Init Command (e.g. module load ...).")
            }
            throw SSHTunnelError.pythonNotFound(stderr.isEmpty ? "ssh exited with \(ssh.terminationStatus)" : stderr)
        }.value
    }

    private func startRemoteServer(
        host: String,
        rootPath: String,
        pythonPath: String,
        computePrefix: String,
        gmtPath: String = "",
        remoteInit: String = "",
        slurmPartition: String = "",
        slurmThresholdGB: String = ""
    ) async throws -> ReadyPayload {
        let rootExpr = Self.remotePathExpr(rootPath)
        let pyQuoted = Self.shellQuote(pythonPath)
        let pyBinDir = Self.shellQuote(URL(fileURLWithPath: pythonPath).deletingLastPathComponent().path)
        let prefix = computePrefix.isEmpty ? "" : "\(computePrefix) "
        var envExtras = ""
        var extraFlags = ""
        if !gmtPath.isEmpty {
            envExtras += " GMT_BIN=\(Self.shellQuote(gmtPath))"
            extraFlags += " --gmt \(Self.shellQuote(gmtPath))"
        }
        if !slurmPartition.isEmpty {
            extraFlags += " --slurm-partition \(Self.shellQuote(slurmPartition))"
        }
        if !slurmThresholdGB.isEmpty, let threshVal = Double(slurmThresholdGB), threshVal >= 0 {
            extraFlags += " --slurm-threshold-gb \(threshVal)"
        }
        let launchCmd = "\(prefix)env PATH=\(pyBinDir):\"$PATH\" PYTHONPATH=\"$HOME/.cache/graticule-remote\"\(envExtras) \(pyQuoted) -B -m graticule --serve --host 127.0.0.1 --port 0 --idle-timeout 3600 --json-startup --root \(rootExpr)\(extraFlags)"
        let innerCmd = remoteInit.isEmpty ? launchCmd : "\(remoteInit) && \(launchCmd)"
        let remoteCmd = "bash -lc \(Self.shellQuote(innerCmd))"

        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        ssh.arguments = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=12",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            host,
            remoteCmd
        ]

        let outPipe = Pipe()
        let errPipe = Pipe()
        ssh.standardInput = Pipe()
        ssh.standardOutput = outPipe
        ssh.standardError = errPipe

        let stderrBox = ByteBufferBox()
        let stdoutBox = ByteBufferBox()

        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        self.stdoutReadHandle = outHandle
        self.stderrReadHandle = errHandle

        errHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: chunk, as: UTF8.self)
            for line in text.split(separator: "\n") {
                stderrBox.appendLine(String(line))
            }
        }

        let readyPayload: ReadyPayload = try await withCheckedThrowingContinuation { continuation in
            let waiter = ReadyWaiter(continuation)

            outHandle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    let detail = stderrBox.tailText.isEmpty ? stdoutBox.tailText : stderrBox.tailText
                    waiter.finish(.failure(SSHTunnelError.launchFailed(detail.isEmpty ? "Remote SSH stream closed unexpectedly." : detail)))
                    return
                }
                for line in waiter.consumeLines(from: chunk) {
                    stdoutBox.appendLine(line)
                    if line.hasPrefix("GRATICULE_READY ") {
                        let jsonText = String(line.dropFirst("GRATICULE_READY ".count))
                        if let data = jsonText.data(using: .utf8),
                           let parsed = try? JSONDecoder().decode(ReadyPayload.self, from: data) {
                            waiter.finish(.success(parsed))
                        } else {
                            waiter.finish(.failure(SSHTunnelError.launchFailed("Malformed startup payload: \(jsonText)")))
                        }
                    }
                }
            }

            ssh.terminationHandler = { proc in
                let detail = stderrBox.tailText
                if proc.terminationStatus != 0 {
                    waiter.finish(.failure(SSHTunnelError.launchFailed(detail.isEmpty ? "ssh exited with status \(proc.terminationStatus)" : detail)))
                } else {
                    waiter.finish(.failure(SSHTunnelError.launchFailed(detail.isEmpty ? "Remote server exited before becoming ready." : detail)))
                }
            }

            do {
                try ssh.run()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                self.processes.setServer(ssh)
            } catch {
                waiter.finish(.failure(SSHTunnelError.launchFailed(error.localizedDescription)))
                return
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + 25.0) {
                waiter.finish(.failure(SSHTunnelError.timeout(stderrBox.tailText)))
            }
        }

        return readyPayload
    }

    private func startTunnel(host: String, localPort: Int, remoteHost: String, remotePort: Int) throws {
        let tunnel = Process()
        tunnel.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        tunnel.arguments = [
            "-N",
            "-o", "BatchMode=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-L", "127.0.0.1:\(localPort):\(remoteHost):\(remotePort)",
            host
        ]
        let errPipe = Pipe()
        tunnel.standardInput = Pipe()
        tunnel.standardOutput = Pipe()
        tunnel.standardError = errPipe

        let errHandle = errPipe.fileHandleForReading
        tunnelStderrHandle = errHandle
        let errBox = ByteBufferBox()
        errHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            errBox.appendRaw(chunk)
        }

        try tunnel.run()
        processes.setTunnel(tunnel)
    }

    private nonisolated static func waitForBootstrap(
        baseURL: URL,
        token: String?,
        timeoutSec: TimeInterval
    ) async throws {
        let url = baseURL.appendingPathComponent("api/bootstrap")
        let deadline = Date().addingTimeInterval(timeoutSec)
        var lastError = "No response"
        while Date() < deadline {
            var req = URLRequest(url: url)
            req.timeoutInterval = 3
            if let token, !token.isEmpty {
                req.setValue(token, forHTTPHeaderField: "X-Graticule-Token")
            }
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    return
                }
                lastError = "Unexpected HTTP status"
            } catch {
                lastError = error.localizedDescription
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        throw SSHTunnelError.tunnelFailed("Tunnel could not reach remote backend: \(lastError)")
    }
}
