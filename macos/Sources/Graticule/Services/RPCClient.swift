import Darwin
import Foundation

enum RPCError: LocalizedError, Sendable {
    case missingPython
    case missingSourceRoot
    case processNotRunning(String)
    case invalidResponse(String)
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .missingPython:
            return "Python runtime was not found. Configure Python in Settings (⌘,)."
        case .missingSourceRoot:
            return "graticule Python source directory was not found. Configure Source Root in Settings (⌘,)."
        case .processNotRunning(let detail):
            return "Backend server stopped: \(detail)"
        case .invalidResponse(let detail):
            return "Invalid backend response: \(detail)"
        case .serverError(let detail):
            return detail
        }
    }
}

private struct LocalReadyPayload: Decodable, Sendable {
    let host: String
    let port: Int
    let token: String?
    let rootDir: String

    enum CodingKeys: String, CodingKey {
        case host
        case port
        case token
        case rootDir = "root_dir"
    }
}

private final class StderrTailBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ chunk: Data) {
        let text = String(decoding: chunk, as: UTF8.self)
        lock.lock()
        for line in text.split(separator: "\n") {
            lines.append(String(line))
        }
        if lines.count > 80 {
            lines.removeFirst(lines.count - 80)
        }
        lock.unlock()
    }

    var summary: String {
        lock.lock()
        let tail = lines.suffix(8).joined(separator: "\n")
        lock.unlock()
        return tail.isEmpty ? "Check Python/GMT configuration in Settings." : tail
    }
}

private final class LocalReadyWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var pending = Data()
    private let continuation: CheckedContinuation<LocalReadyPayload, Error>

    init(_ continuation: CheckedContinuation<LocalReadyPayload, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<LocalReadyPayload, Error>) {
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

actor RPCClient {
    private enum Mode {
        case local
        case remote(RemoteConnectionConfig)
    }

    private var mode: Mode = .local
    private var localProcess: Process?
    private var localConfig: RemoteConnectionConfig?
    private var localOutHandle: FileHandle?
    private var localErrHandle: FileHandle?
    private var launchConfig: (python: String, gmt: String?, root: String)?

    private let terminationLock = NSLock()
    private nonisolated(unsafe) var liveProcess: Process?
    private nonisolated(unsafe) var livePreviewDir: URL?
    private var previewDir: URL?

    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 300
        return URLSession(configuration: cfg)
    }()

    nonisolated func terminateImmediately() {
        terminationLock.lock()
        let proc = liveProcess
        let dir = livePreviewDir
        liveProcess = nil
        livePreviewDir = nil
        terminationLock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
        }
        if let dir {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func setLiveProcess(_ proc: Process?) {
        terminationLock.lock()
        liveProcess = proc
        terminationLock.unlock()
    }

    private func setLivePreviewDir(_ dir: URL?) {
        terminationLock.lock()
        livePreviewDir = dir
        terminationLock.unlock()
    }

    private func ensurePreviewDir() throws -> URL {
        if let existing = previewDir {
            return existing
        }
        let created = FileManager.default.temporaryDirectory
            .appendingPathComponent("graticule_previews_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        previewDir = created
        setLivePreviewDir(created)
        return created
    }

    private func cleanupPreviews() {
        if let dir = previewDir {
            try? FileManager.default.removeItem(at: dir)
        }
        previewDir = nil
        setLivePreviewDir(nil)
    }

    func configure(pythonPath: String?, gmtPath: String?, sourceRoot: String?) {
        guard let pythonPath, let sourceRoot else {
            launchConfig = nil
            return
        }
        launchConfig = (pythonPath, gmtPath, sourceRoot)
    }

    func restart(pythonPath: String?, gmtPath: String?, sourceRoot: String?) async {
        await shutdown()
        configure(pythonPath: pythonPath, gmtPath: gmtPath, sourceRoot: sourceRoot)
    }

    func configureRemote(_ config: RemoteConnectionConfig) async {
        await shutdown()
        cleanupPreviews()
        _ = try? ensurePreviewDir()
        mode = .remote(config)
    }

    func clearRemote() {
        mode = .local
        cleanupPreviews()
    }

    private func activeConfig() async throws -> RemoteConnectionConfig {
        switch mode {
        case .remote(let cfg):
            return cfg
        case .local:
            return try await ensureLocalServerStarted()
        }
    }

    private func ensureLocalServerStarted() async throws -> RemoteConnectionConfig {
        if let proc = localProcess, proc.isRunning, let cfg = localConfig {
            return cfg
        }
        guard let cfg = launchConfig else {
            if BackendEnvironment.detectPythonPath() == nil {
                throw RPCError.missingPython
            }
            throw RPCError.missingSourceRoot
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cfg.python)
        proc.arguments = [
            "-B", "-m", "graticule", "--serve",
            "--host", "127.0.0.1",
            "--port", "0",
            "--root", "/",
            "--json-startup"
        ]
        proc.currentDirectoryURL = URL(fileURLWithPath: cfg.root)

        var env = ProcessInfo.processInfo.environment
        let existingPyPath = env["PYTHONPATH"]
        env["PYTHONPATH"] = existingPyPath.map { "\(cfg.root):\($0)" } ?? cfg.root
        if let gmt = cfg.gmt {
            env["GMT_BIN"] = gmt
            let gmtDir = URL(fileURLWithPath: gmt).deletingLastPathComponent().path
            env["PATH"] = "\(gmtDir):\(env["PATH"] ?? "/usr/bin:/bin")"
        }
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let stderrBox = StderrTailBox()
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        localOutHandle = outHandle
        localErrHandle = errHandle

        errHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            stderrBox.append(chunk)
        }

        let ready: LocalReadyPayload = try await withCheckedThrowingContinuation { continuation in
            let waiter = LocalReadyWaiter(continuation)

            outHandle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    waiter.finish(.failure(RPCError.processNotRunning(stderrBox.summary)))
                    return
                }
                for line in waiter.consumeLines(from: chunk) {
                    if line.hasPrefix("GRATICULE_READY ") {
                        let jsonText = String(line.dropFirst("GRATICULE_READY ".count))
                        if let data = jsonText.data(using: .utf8),
                           let parsed = try? JSONDecoder().decode(LocalReadyPayload.self, from: data) {
                            waiter.finish(.success(parsed))
                        } else {
                            waiter.finish(.failure(RPCError.invalidResponse("Malformed startup JSON: \(jsonText)")))
                        }
                    }
                }
            }

            proc.terminationHandler = { terminated in
                let status = terminated.terminationStatus
                waiter.finish(.failure(RPCError.processNotRunning("exit code \(status). \(stderrBox.summary)")))
            }

            do {
                try proc.run()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
            } catch {
                waiter.finish(.failure(RPCError.processNotRunning(error.localizedDescription)))
                return
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + 20.0) {
                waiter.finish(.failure(RPCError.processNotRunning("Startup timed out. \(stderrBox.summary)")))
            }
        }

        // Stop retaining stdout reader lines once ready.
        outHandle.readabilityHandler = nil
        guard let baseURL = URL(string: "http://\(ready.host):\(ready.port)") else {
            proc.terminate()
            throw RPCError.invalidResponse("Invalid local server address \(ready.host):\(ready.port)")
        }
        let webURL: URL = {
            if let token = ready.token, !token.isEmpty,
               let full = URL(string: "\(baseURL.absoluteString)/?token=\(token)") {
                return full
            }
            return baseURL
        }()
        let connection = RemoteConnectionConfig(
            baseURL: baseURL,
            token: ready.token,
            label: "Local",
            rootDir: ready.rootDir,
            webURL: webURL,
            isSSHManaged: false,
            sshHost: nil,
            remotePID: nil
        )
        localProcess = proc
        localConfig = connection
        setLiveProcess(proc)
        proc.terminationHandler = { [weak self] _ in
            Task {
                await self?.handleLocalTermination()
            }
        }
        return connection
    }

    private func handleLocalTermination() {
        localProcess = nil
        localConfig = nil
        localOutHandle?.readabilityHandler = nil
        localErrHandle?.readabilityHandler = nil
        localOutHandle = nil
        localErrHandle = nil
        setLiveProcess(nil)
    }

    private static func encodeToDict<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RPCError.invalidResponse("Failed to serialize request payload")
        }
        return dict
    }

    private func httpRequest(
        httpMethod: String,
        path: String,
        query: [URLQueryItem] = [],
        jsonBody: [String: Any]? = nil,
        config: RemoteConnectionConfig
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = config.authorizedURL(path: path, query: query) else {
            throw RPCError.invalidResponse("Invalid server URL for \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = httpMethod
        if let token = config.token, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Graticule-Token")
        }
        if let jsonBody {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody, options: [])
        }
        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RPCError.invalidResponse("Non-HTTP response for \(path)")
        }
        return (data, http)
    }

    private func unwrapEnvelope(_ data: Data, status: Int, path: String) throws -> Data {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if !(200...299).contains(status) {
                throw RPCError.serverError("HTTP \(status) on \(path)")
            }
            throw RPCError.invalidResponse("Expected JSON object on \(path)")
        }
        let ok = (obj["ok"] as? Bool) ?? false
        if !ok || !(200...299).contains(status) {
            let msg = (obj["error"] as? String) ?? "HTTP \(status) on \(path)"
            throw RPCError.serverError(msg)
        }
        let resultObj = obj["result"] ?? [String: Any]()
        return try JSONSerialization.data(withJSONObject: resultObj, options: [])
    }

    private func getJSON<Response: Decodable>(
        path: String,
        query: [URLQueryItem] = [],
        as type: Response.Type = Response.self
    ) async throws -> Response {
        let config = try await activeConfig()
        let (data, http) = try await httpRequest(httpMethod: "GET", path: path, query: query, config: config)
        let payload = try unwrapEnvelope(data, status: http.statusCode, path: path)
        do {
            return try JSONDecoder().decode(Response.self, from: payload)
        } catch {
            throw RPCError.invalidResponse("\(path): \(error.localizedDescription)")
        }
    }

    private func postRaw(path: String, params: [String: Any]) async throws -> (Data, RemoteConnectionConfig) {
        let config = try await activeConfig()
        let (data, http) = try await httpRequest(httpMethod: "POST", path: path, jsonBody: params, config: config)
        let payload = try unwrapEnvelope(data, status: http.statusCode, path: path)
        return (payload, config)
    }

    private func postJSON<Response: Decodable>(
        path: String,
        params: [String: Any],
        as type: Response.Type = Response.self
    ) async throws -> Response {
        let (payload, _) = try await postRaw(path: path, params: params)
        do {
            return try JSONDecoder().decode(Response.self, from: payload)
        } catch {
            throw RPCError.invalidResponse("\(path): \(error.localizedDescription)")
        }
    }

    private func downloadPreview(
        imageURLPath: String,
        previewID: String,
        config: RemoteConnectionConfig
    ) async throws -> String {
        let (data, http) = try await httpRequest(httpMethod: "GET", path: imageURLPath, config: config)
        guard (200...299).contains(http.statusCode) else {
            throw RPCError.serverError("Failed to download preview (HTTP \(http.statusCode))")
        }
        let dir = try ensurePreviewDir()
        let safeID = previewID.replacingOccurrences(of: "/", with: "_")
        let dest = dir.appendingPathComponent("\(safeID).png")
        try data.write(to: dest, options: .atomic)
        return dest.path
    }

    func listRemoteDirectory(path: String? = nil) async throws -> RemoteDirectoryListing {
        var query: [URLQueryItem] = []
        if let path, !path.isEmpty {
            query.append(URLQueryItem(name: "dir", value: path))
        }
        return try await getJSON(path: "/api/files", query: query)
    }

    func getEnvironment() async throws -> ServerEnvironmentStatus {
        try await getJSON(path: "/api/environment")
    }

    func updateEnvironment(
        gmtBin: String,
        slurmEnabled: Bool,
        slurmPartition: String,
        slurmThresholdGB: Double
    ) async throws -> ServerEnvironmentStatus {
        let params: [String: Any] = [
            "gmt_bin": gmtBin,
            "slurm_enabled": slurmEnabled,
            "slurm_partition": slurmPartition,
            "slurm_threshold_gb": max(0.0, slurmThresholdGB)
        ]
        return try await postJSON(path: "/api/environment", params: params)
    }

    func ping() async throws -> ServerInfo {
        struct BootstrapDTO: Decodable {
            let version: String
            let gmtVersion: String?
            let gmtBin: String?
            let gsAvailable: Bool
            let gsBin: String?
            let python: String?

            enum CodingKeys: String, CodingKey {
                case version
                case gmtVersion = "gmt_version"
                case gmtBin = "gmt_bin"
                case gsAvailable = "gs_available"
                case gsBin = "gs_bin"
                case python
            }
        }
        let boot: BootstrapDTO = try await getJSON(path: "/api/bootstrap")
        return ServerInfo(
            version: boot.version,
            gmtVersion: boot.gmtVersion ?? "",
            gmtBin: boot.gmtBin ?? "remote",
            gsBin: boot.gsBin ?? (boot.gsAvailable ? "gs" : nil),
            python: boot.python ?? "remote"
        )
    }

    func openDataset(path: String) async throws -> DatasetMeta {
        try await postJSON(path: "/api/open_dataset", params: ["path": path])
    }

    func recommendProjections(
        region: [Double]?,
        varName: String,
        varAttrs: [String: String],
        isGeographic: Bool,
        isTrack: Bool = false
    ) async throws -> [ProjectionOption] {
        struct Wrapper: Decodable {
            let projections: [ProjectionOption]
        }
        var params: [String: Any] = [
            "var_name": varName,
            "var_attrs": varAttrs,
            "is_geographic": isGeographic,
            "is_track": isTrack
        ]
        if let region {
            params["region"] = region
        }
        let wrapped: Wrapper = try await postJSON(path: "/api/recommend_projections", params: params)
        return wrapped.projections
    }

    func render(
        config: PlotConfig,
        outputPath: String? = nil,
        isExport: Bool = false,
        includeHover: Bool = true,
        canvasPixels: [Int]? = nil
    ) async throws -> RenderResult {
        let serverCfg = try await activeConfig()
        if isExport, let outputPath {
            let url = URL(fileURLWithPath: outputPath)
            let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased()
            let params: [String: Any] = [
                "config": try Self.encodeToDict(config),
                "format": ext,
                "filename": url.lastPathComponent
            ]
            let (data, http) = try await httpRequest(httpMethod: "POST", path: "/api/export", jsonBody: params, config: serverCfg)
            guard (200...299).contains(http.statusCode) else {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let msg = obj["error"] as? String {
                    throw RPCError.serverError(msg)
                }
                throw RPCError.serverError("Export failed (HTTP \(http.statusCode))")
            }
            try data.write(to: url, options: .atomic)
            return RenderResult(
                imagePath: outputPath,
                resolvedConfig: config,
                mapBbox: nil,
                dimsCm: nil,
                hoverGridSize: 0,
                hoverB64: nil,
                elapsedSec: 0,
                executedOn: nil
            )
        }

        var params: [String: Any] = [
            "config": try Self.encodeToDict(config),
            "include_hover": includeHover
        ]
        if let canvasPixels { params["canvas_pixels"] = canvasPixels }
        let (raw, activeCfg) = try await postRaw(path: "/api/render", params: params)
        struct RenderDTO: Decodable {
            let previewId: String
            let imageUrl: String
            let resolvedConfig: PlotConfig
            let mapBbox: [Double]?
            let dimsCm: [Double]?
            let hoverGridSize: Int
            let hoverB64: String?
            let elapsedSec: Double
            let executedOn: String?

            enum CodingKeys: String, CodingKey {
                case previewId = "preview_id"
                case imageUrl = "image_url"
                case resolvedConfig = "resolved_config"
                case mapBbox = "map_bbox"
                case dimsCm = "dims_cm"
                case hoverGridSize = "hover_grid_size"
                case hoverB64 = "hover_b64"
                case elapsedSec = "elapsed_sec"
                case executedOn = "executed_on"
            }
        }
        let dto = try JSONDecoder().decode(RenderDTO.self, from: raw)
        let localPath = try await downloadPreview(
            imageURLPath: dto.imageUrl,
            previewID: dto.previewId,
            config: activeCfg
        )
        return RenderResult(
            imagePath: localPath,
            resolvedConfig: dto.resolvedConfig,
            mapBbox: dto.mapBbox,
            dimsCm: dto.dimsCm,
            hoverGridSize: dto.hoverGridSize,
            hoverB64: dto.hoverB64,
            elapsedSec: dto.elapsedSec,
            executedOn: dto.executedOn
        )
    }

    func sampleValue(at point: HoverPosition, config: PlotConfig) async throws -> Double? {
        struct Sample: Decodable { let value: Double? }
        let params: [String: Any] = [
            "grid_spec": config.gridSpec,
            "is_geographic": config.isGeographic,
            "x": point.lon, "y": point.lat,
            "tolerance": [point.toleranceX, point.toleranceY]
        ]
        let sample: Sample = try await postJSON(path: "/api/sample_value", params: params)
        return sample.value
    }

    func selectionRegion(
        u0: Double,
        v0: Double,
        u1: Double,
        v1: Double,
        region: [Double],
        projection: String,
        dimsCm: [Double],
        gmtConf: String = "",
        exact: Bool = false
    ) async throws -> [Double]? {
        struct Wrapper: Decodable {
            let region: [Double]?
        }
        let params: [String: Any] = [
            "u0": u0,
            "v0": v0,
            "u1": u1,
            "v1": v1,
            "region": region,
            "projection": projection,
            "dims_cm": dimsCm,
            "gmt_conf": gmtConf,
            "exact": exact
        ]
        let wrapped: Wrapper = try await postJSON(path: "/api/selection_region", params: params)
        return wrapped.region
    }

    func generateScript(config: PlotConfig, outputFilename: String = "output.png") async throws -> String {
        struct Wrapper: Decodable {
            let script: String
        }
        let params: [String: Any] = [
            "config": try Self.encodeToDict(config),
            "output_filename": outputFilename
        ]
        let wrapped: Wrapper = try await postJSON(path: "/api/generate_script", params: params)
        return wrapped.script
    }

    func parseScript(_ script: String, fallback: PlotConfig) async throws -> PlotConfig {
        struct Wrapper: Decodable {
            let config: PlotConfig
        }
        let params: [String: Any] = [
            "script": script,
            "fallback_config": try Self.encodeToDict(fallback)
        ]
        let wrapped: Wrapper = try await postJSON(path: "/api/parse_script", params: params)
        return wrapped.config
    }

    func runScript(_ script: String, fallback: PlotConfig) async throws -> ScriptRunResult {
        let params: [String: Any] = [
            "script": script,
            "fallback_config": try Self.encodeToDict(fallback)
        ]
        struct ScriptDTO: Decodable {
            let previewId: String?
            let imageUrl: String?
            let parsedConfig: PlotConfig?
            let stdout: String
            let stderr: String

            enum CodingKeys: String, CodingKey {
                case previewId = "preview_id"
                case imageUrl = "image_url"
                case parsedConfig = "parsed_config"
                case stdout
                case stderr
            }
        }
        let (raw, activeCfg) = try await postRaw(path: "/api/run_script", params: params)
        let dto = try JSONDecoder().decode(ScriptDTO.self, from: raw)
        var localImage: String?
        if let imageUrl = dto.imageUrl, let previewId = dto.previewId {
            localImage = try await downloadPreview(imageURLPath: imageUrl, previewID: previewId, config: activeCfg)
        }
        return ScriptRunResult(
            imagePath: localImage,
            parsedConfig: dto.parsedConfig,
            stdout: dto.stdout,
            stderr: dto.stderr
        )
    }

    func cnBorderStatus(explicitDir: String = "") async throws -> CNBorderStatus {
        try await postJSON(path: "/api/cn_border_status", params: ["cn_border_dir": explicitDir])
    }

    func installCNBorder(destDir: String? = nil, zipPath: String? = nil) async throws -> CNBorderStatus {
        var params: [String: Any] = [:]
        if let destDir, !destDir.isEmpty {
            params["dest_dir"] = destDir
        }
        if let zipPath, !zipPath.isEmpty {
            params["zip_path"] = zipPath
        }
        return try await postJSON(path: "/api/install_cn_border", params: params)
    }

    func requestShutdown() async {
        guard case .remote(let cfg) = mode else { return }
        guard let url = cfg.authorizedURL(path: "/api/shutdown") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 2.0
        if let token = cfg.token, !token.isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-Graticule-Token")
        }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        _ = try? await urlSession.data(for: req)
    }

    func shutdown() async {
        guard let proc = localProcess, proc.isRunning else {
            handleLocalTermination()
            return
        }
        proc.terminate()
        for _ in 0..<8 where proc.isRunning {
            try? await Task.sleep(for: .milliseconds(30))
        }
        handleLocalTermination()
    }
}
