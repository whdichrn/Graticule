import Darwin
import Foundation

private final class UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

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
            return "Backend process stopped: \(detail)"
        case .invalidResponse(let detail):
            return "Invalid backend response: \(detail)"
        case .serverError(let detail):
            return detail
        }
    }
}

private struct RPCEnvelope: Decodable {
    let id: Int?
    let ok: Bool
    let result: AnyDecodable?
    let error: String?
}

private struct AnyDecodable: Decodable {
    let rawData: Data

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try Self.decodeValue(from: container)
        self.rawData = try JSONSerialization.data(withJSONObject: value, options: [])
    }

    private static func decodeValue(from container: SingleValueDecodingContainer) throws -> Any {
        if container.decodeNil() {
            return NSNull()
        }
        if let boolVal = try? container.decode(Bool.self) {
            return boolVal
        }
        if let intVal = try? container.decode(Int.self) {
            return intVal
        }
        if let doubleVal = try? container.decode(Double.self) {
            return doubleVal
        }
        if let strVal = try? container.decode(String.self) {
            return strVal
        }
        if let arrVal = try? container.decode([AnyDecodableValue].self) {
            return arrVal.map(\.value)
        }
        if let dictVal = try? container.decode([String: AnyDecodableValue].self) {
            return dictVal.mapValues(\.value)
        }
        return NSNull()
    }
}

private struct AnyDecodableValue: Decodable {
    let value: Any

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = NSNull()
        } else if let b = try? container.decode(Bool.self) {
            value = b
        } else if let i = try? container.decode(Int.self) {
            value = i
        } else if let d = try? container.decode(Double.self) {
            value = d
        } else if let s = try? container.decode(String.self) {
            value = s
        } else if let arr = try? container.decode([AnyDecodableValue].self) {
            value = arr.map(\.value)
        } else if let dict = try? container.decode([String: AnyDecodableValue].self) {
            value = dict.mapValues(\.value)
        } else {
            value = NSNull()
        }
    }
}

actor RPCClient {
    private enum Mode {
        case local
        case remote(RemoteConnectionConfig)
    }

    private var mode: Mode = .local
    private var process: Process?
    private var stdinPipe: Pipe?
    private let terminationLock = NSLock()
    private nonisolated(unsafe) var liveProcess: Process?
    private nonisolated(unsafe) var liveStdinPipe: Pipe?
    private nonisolated(unsafe) var liveRemotePreviewDir: URL?
    private var remotePreviewDir: URL?
    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 300
        return URLSession(configuration: cfg)
    }()
    private var stdoutTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private var nextID: Int = 1
    private var waiters: [Int: CheckedContinuation<Data, Error>] = [:]
    private var stderrBuffer: [String] = []
    private var launchConfig: (python: String, gmt: String?, root: String)?

    nonisolated func terminateImmediately() {
        terminationLock.lock()
        let proc = liveProcess
        let pipe = liveStdinPipe
        let previewDir = liveRemotePreviewDir
        liveProcess = nil
        liveStdinPipe = nil
        liveRemotePreviewDir = nil
        terminationLock.unlock()

        try? pipe?.fileHandleForWriting.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
        if let previewDir {
            try? FileManager.default.removeItem(at: previewDir)
        }
    }

    private func setLiveHandles(process: Process?, stdinPipe: Pipe?) {
        terminationLock.lock()
        liveProcess = process
        liveStdinPipe = stdinPipe
        terminationLock.unlock()
    }

    private func setLiveRemotePreviewDir(_ dir: URL?) {
        terminationLock.lock()
        liveRemotePreviewDir = dir
        terminationLock.unlock()
    }

    func configureRemote(_ config: RemoteConnectionConfig) async {
        await shutdown()
        cleanupRemotePreviews()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("graticule_remote_previews_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        remotePreviewDir = dir
        setLiveRemotePreviewDir(dir)
        mode = .remote(config)
    }

    func clearRemote() {
        mode = .local
        cleanupRemotePreviews()
    }

    private func cleanupRemotePreviews() {
        if let dir = remotePreviewDir {
            try? FileManager.default.removeItem(at: dir)
        }
        remotePreviewDir = nil
        setLiveRemotePreviewDir(nil)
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

    private func ensureStarted() throws {
        if let process, process.isRunning {
            return
        }
        guard let cfg = launchConfig else {
            if BackendEnvironment.detectPythonPath() == nil {
                throw RPCError.missingPython
            }
            throw RPCError.missingSourceRoot
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cfg.python)
        proc.arguments = ["-B", "-m", "graticule.backend.rpc_server"]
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

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        stderrBuffer.removeAll()

        proc.terminationHandler = { [weak self] terminated in
            let status = terminated.terminationStatus
            Task {
                await self?.handleTermination(status: status)
            }
        }

        try proc.run()
        self.process = proc
        self.stdinPipe = inPipe
        setLiveHandles(process: proc, stdinPipe: inPipe)

        let outStream = Self.makeLineStream(from: outPipe.fileHandleForReading, label: "io.graticule.rpc.stdout")
        stdoutTask = Task.detached(priority: .userInitiated) { [weak self] in
            for await line in outStream {
                await self?.handleLine(line)
            }
            await self?.handleEOF()
        }

        let errStream = Self.makeLineStream(from: errPipe.fileHandleForReading, label: "io.graticule.rpc.stderr")
        stderrTask = Task.detached(priority: .utility) { [weak self] in
            for await line in errStream {
                await self?.appendStderr(line)
            }
        }
    }

    private nonisolated static func makeLineStream(from handle: FileHandle, label: String) -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let box = UncheckedSendableBox(handle)
        DispatchQueue(label: label).async {
            let fileHandle = box.value
            let fd = fileHandle.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 8192)
            var pending = Data()

            while true {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n > 0 {
                    pending.append(contentsOf: buffer[0..<n])
                    while let nl = pending.firstIndex(of: 0x0A) {
                        var lineSlice = pending[pending.startIndex..<nl]
                        if lineSlice.last == 0x0D {
                            lineSlice = lineSlice.dropLast()
                        }
                        continuation.yield(String(decoding: lineSlice, as: UTF8.self))
                        pending.removeSubrange(pending.startIndex...nl)
                    }
                } else if n == 0 {
                    if !pending.isEmpty {
                        continuation.yield(String(decoding: pending, as: UTF8.self))
                    }
                    break
                } else {
                    if errno == EINTR {
                        continue
                    }
                    break
                }
            }
            continuation.finish()
        }
        return stream
    }

    private func appendStderr(_ line: String) {
        stderrBuffer.append(line)
        if stderrBuffer.count > 80 {
            stderrBuffer.removeFirst(stderrBuffer.count - 80)
        }
    }

    private func handleLine(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = jsonObject["id"] as? Int else {
            return
        }
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        let ok = (jsonObject["ok"] as? Bool) ?? false
        if ok {
            let resultObj = jsonObject["result"] ?? [String: Any]()
            do {
                let resultData = try JSONSerialization.data(withJSONObject: resultObj, options: [])
                waiter.resume(returning: resultData)
            } catch {
                waiter.resume(throwing: RPCError.invalidResponse(error.localizedDescription))
            }
        } else {
            let message = (jsonObject["error"] as? String) ?? "Unknown backend error"
            waiter.resume(throwing: RPCError.serverError(message))
        }
    }

    private func handleEOF() {
        failPending(reason: stderrSummary())
    }

    private func handleTermination(status: Int32) {
        process = nil
        stdinPipe = nil
        setLiveHandles(process: nil, stdinPipe: nil)
        failPending(reason: "exit code \(status). \(stderrSummary())")
    }

    private func stderrSummary() -> String {
        let tail = stderrBuffer.suffix(8).joined(separator: "\n")
        return tail.isEmpty ? "Check Python/GMT configuration in Settings." : tail
    }

    private func failPending(reason: String) {
        let pending = waiters
        waiters.removeAll()
        for (_, waiter) in pending {
            waiter.resume(throwing: RPCError.processNotRunning(reason))
        }
    }

    private func callRaw(method: String, params: [String: Any] = [:]) async throws -> Data {
        try ensureStarted()
        guard let pipe = stdinPipe else {
            throw RPCError.processNotRunning("stdin closed")
        }
        let reqID = nextID
        nextID += 1

        let payload: [String: Any] = [
            "id": reqID,
            "method": method,
            "params": params
        ]
        var lineData = try JSONSerialization.data(withJSONObject: payload, options: [])
        lineData.append(0x0A)

        return try await withCheckedThrowingContinuation { continuation in
            waiters[reqID] = continuation
            do {
                try pipe.fileHandleForWriting.write(contentsOf: lineData)
            } catch {
                if let removed = waiters.removeValue(forKey: reqID) {
                    removed.resume(throwing: RPCError.processNotRunning(error.localizedDescription))
                }
            }
        }
    }

    private func call<Response: Decodable>(
        method: String,
        params: [String: Any] = [:],
        as type: Response.Type = Response.self
    ) async throws -> Response {
        let data = try await callRaw(method: method, params: params)
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw RPCError.invalidResponse("\(method): \(error.localizedDescription)")
        }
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
            throw RPCError.invalidResponse("Invalid remote URL for \(path)")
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

    private func remoteGetJSON<Response: Decodable>(
        path: String,
        query: [URLQueryItem] = [],
        config: RemoteConnectionConfig,
        as type: Response.Type = Response.self
    ) async throws -> Response {
        let (data, http) = try await httpRequest(httpMethod: "GET", path: path, query: query, config: config)
        let payload = try unwrapEnvelope(data, status: http.statusCode, path: path)
        do {
            return try JSONDecoder().decode(Response.self, from: payload)
        } catch {
            throw RPCError.invalidResponse("\(path): \(error.localizedDescription)")
        }
    }

    private func remotePostRaw(
        path: String,
        params: [String: Any],
        config: RemoteConnectionConfig
    ) async throws -> Data {
        let (data, http) = try await httpRequest(httpMethod: "POST", path: path, jsonBody: params, config: config)
        return try unwrapEnvelope(data, status: http.statusCode, path: path)
    }

    private func remotePostJSON<Response: Decodable>(
        path: String,
        params: [String: Any],
        config: RemoteConnectionConfig,
        as type: Response.Type = Response.self
    ) async throws -> Response {
        let payload = try await remotePostRaw(path: path, params: params, config: config)
        do {
            return try JSONDecoder().decode(Response.self, from: payload)
        } catch {
            throw RPCError.invalidResponse("\(path): \(error.localizedDescription)")
        }
    }

    private func downloadRemotePreview(
        imageURLPath: String,
        previewID: String,
        config: RemoteConnectionConfig
    ) async throws -> String {
        let (data, http) = try await httpRequest(httpMethod: "GET", path: imageURLPath, config: config)
        guard (200...299).contains(http.statusCode) else {
            throw RPCError.serverError("Failed to download preview (HTTP \(http.statusCode))")
        }
        let dir: URL
        if let existing = remotePreviewDir {
            dir = existing
        } else {
            let created = FileManager.default.temporaryDirectory
                .appendingPathComponent("graticule_remote_previews_\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
            remotePreviewDir = created
            setLiveRemotePreviewDir(created)
            dir = created
        }
        let safeID = previewID.replacingOccurrences(of: "/", with: "_")
        let dest = dir.appendingPathComponent("\(safeID).png")
        try data.write(to: dest, options: .atomic)
        return dest.path
    }

    func listRemoteDirectory(path: String? = nil) async throws -> RemoteDirectoryListing {
        guard case .remote(let config) = mode else {
            throw RPCError.serverError("Not connected to a remote server.")
        }
        var query: [URLQueryItem] = []
        if let path, !path.isEmpty {
            query.append(URLQueryItem(name: "dir", value: path))
        }
        return try await remoteGetJSON(path: "/api/files", query: query, config: config)
    }

    func ping() async throws -> ServerInfo {
        if case .remote(let config) = mode {
            struct BootstrapDTO: Decodable {
                let version: String
                let gmtVersion: String
                let gsAvailable: Bool
                let gsBin: String?
                let python: String?

                enum CodingKeys: String, CodingKey {
                    case version
                    case gmtVersion = "gmt_version"
                    case gsAvailable = "gs_available"
                    case gsBin = "gs_bin"
                    case python
                }
            }
            let boot: BootstrapDTO = try await remoteGetJSON(path: "/api/bootstrap", config: config)
            return ServerInfo(
                version: boot.version,
                gmtVersion: boot.gmtVersion,
                gmtBin: "remote",
                gsBin: boot.gsBin ?? (boot.gsAvailable ? "gs" : nil),
                python: boot.python ?? "remote"
            )
        }
        return try await call(method: "ping")
    }

    func openDataset(path: String) async throws -> DatasetMeta {
        if case .remote(let config) = mode {
            return try await remotePostJSON(path: "/api/open_dataset", params: ["path": path], config: config)
        }
        return try await call(method: "open_dataset", params: ["path": path])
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
        if case .remote(let config) = mode {
            let wrapped: Wrapper = try await remotePostJSON(path: "/api/recommend_projections", params: params, config: config)
            return wrapped.projections
        }
        let wrapped: Wrapper = try await call(method: "recommend_projections", params: params)
        return wrapped.projections
    }

    func render(
        config: PlotConfig,
        outputPath: String? = nil,
        isExport: Bool = false,
        includeHover: Bool = true,
        canvasPixels: [Int]? = nil
    ) async throws -> RenderResult {
        if case .remote(let remoteCfg) = mode {
            if isExport, let outputPath {
                let url = URL(fileURLWithPath: outputPath)
                let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased()
                let params: [String: Any] = [
                    "config": try Self.encodeToDict(config),
                    "format": ext,
                    "filename": url.lastPathComponent
                ]
                let (data, http) = try await httpRequest(httpMethod: "POST", path: "/api/export", jsonBody: params, config: remoteCfg)
                guard (200...299).contains(http.statusCode) else {
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let msg = obj["error"] as? String {
                        throw RPCError.serverError(msg)
                    }
                    throw RPCError.serverError("Remote export failed (HTTP \(http.statusCode))")
                }
                try data.write(to: url, options: .atomic)
                return RenderResult(
                    imagePath: outputPath,
                    resolvedConfig: config,
                    mapBbox: nil,
                    dimsCm: nil,
                    hoverGridSize: 0,
                    hoverB64: nil,
                    elapsedSec: 0
                )
            }

            var params: [String: Any] = [
                "config": try Self.encodeToDict(config),
                "include_hover": includeHover
            ]
            if let canvasPixels { params["canvas_pixels"] = canvasPixels }
            let raw = try await remotePostRaw(path: "/api/render", params: params, config: remoteCfg)
            struct RemoteRenderDTO: Decodable {
                let previewId: String
                let imageUrl: String
                let resolvedConfig: PlotConfig
                let mapBbox: [Double]?
                let dimsCm: [Double]?
                let hoverGridSize: Int
                let hoverB64: String?
                let elapsedSec: Double

                enum CodingKeys: String, CodingKey {
                    case previewId = "preview_id"
                    case imageUrl = "image_url"
                    case resolvedConfig = "resolved_config"
                    case mapBbox = "map_bbox"
                    case dimsCm = "dims_cm"
                    case hoverGridSize = "hover_grid_size"
                    case hoverB64 = "hover_b64"
                    case elapsedSec = "elapsed_sec"
                }
            }
            let dto = try JSONDecoder().decode(RemoteRenderDTO.self, from: raw)
            let localPath = try await downloadRemotePreview(
                imageURLPath: dto.imageUrl,
                previewID: dto.previewId,
                config: remoteCfg
            )
            return RenderResult(
                imagePath: localPath,
                resolvedConfig: dto.resolvedConfig,
                mapBbox: dto.mapBbox,
                dimsCm: dto.dimsCm,
                hoverGridSize: dto.hoverGridSize,
                hoverB64: dto.hoverB64,
                elapsedSec: dto.elapsedSec
            )
        }

        var params: [String: Any] = [
            "config": try Self.encodeToDict(config),
            "is_export": isExport,
            "include_hover": includeHover
        ]
        if let canvasPixels, !isExport { params["canvas_pixels"] = canvasPixels }
        if let outputPath {
            params["output_path"] = outputPath
        }
        return try await call(method: "render", params: params)
    }

    func sampleValue(at point: HoverPosition, config: PlotConfig) async throws -> Double? {
        struct Sample: Decodable { let value: Double? }
        let params: [String: Any] = [
            "grid_spec": config.gridSpec,
            "is_geographic": config.isGeographic,
            "x": point.lon, "y": point.lat,
            "tolerance": [point.toleranceX, point.toleranceY]
        ]
        if case .remote(let remoteCfg) = mode {
            let sample: Sample = try await remotePostJSON(path: "/api/sample_value", params: params, config: remoteCfg)
            return sample.value
        }
        let sample: Sample = try await call(method: "sample_value", params: params)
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
        gmtConf: String = ""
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
            "gmt_conf": gmtConf
        ]
        if case .remote(let remoteCfg) = mode {
            let wrapped: Wrapper = try await remotePostJSON(path: "/api/selection_region", params: params, config: remoteCfg)
            return wrapped.region
        }
        let wrapped: Wrapper = try await call(method: "selection_region", params: params)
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
        if case .remote(let remoteCfg) = mode {
            let wrapped: Wrapper = try await remotePostJSON(path: "/api/generate_script", params: params, config: remoteCfg)
            return wrapped.script
        }
        let wrapped: Wrapper = try await call(method: "generate_script", params: params)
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
        if case .remote(let remoteCfg) = mode {
            let wrapped: Wrapper = try await remotePostJSON(path: "/api/parse_script", params: params, config: remoteCfg)
            return wrapped.config
        }
        let wrapped: Wrapper = try await call(method: "parse_script", params: params)
        return wrapped.config
    }

    func runScript(_ script: String, fallback: PlotConfig) async throws -> ScriptRunResult {
        let params: [String: Any] = [
            "script": script,
            "fallback_config": try Self.encodeToDict(fallback)
        ]
        if case .remote(let remoteCfg) = mode {
            struct RemoteScriptDTO: Decodable {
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
            let dto: RemoteScriptDTO = try await remotePostJSON(path: "/api/run_script", params: params, config: remoteCfg)
            var localImage: String?
            if let imageUrl = dto.imageUrl, let previewId = dto.previewId {
                localImage = try await downloadRemotePreview(imageURLPath: imageUrl, previewID: previewId, config: remoteCfg)
            }
            return ScriptRunResult(
                imagePath: localImage,
                parsedConfig: dto.parsedConfig,
                stdout: dto.stdout,
                stderr: dto.stderr
            )
        }
        return try await call(method: "run_script", params: params)
    }

    func cnBorderStatus(explicitDir: String = "") async throws -> CNBorderStatus {
        if case .remote(let remoteCfg) = mode {
            return try await remotePostJSON(path: "/api/cn_border_status", params: ["cn_border_dir": explicitDir], config: remoteCfg)
        }
        return try await call(method: "cn_border_status", params: ["cn_border_dir": explicitDir])
    }

    func installCNBorder(destDir: String? = nil, zipPath: String? = nil) async throws -> CNBorderStatus {
        var params: [String: Any] = [:]
        if let destDir, !destDir.isEmpty {
            params["dest_dir"] = destDir
        }
        if let zipPath, !zipPath.isEmpty {
            params["zip_path"] = zipPath
        }
        if case .remote(let remoteCfg) = mode {
            return try await remotePostJSON(path: "/api/install_cn_border", params: params, config: remoteCfg)
        }
        return try await call(method: "install_cn_border", params: params)
    }

    func shutdown() async {
        guard let proc = process, proc.isRunning else {
            stdoutTask?.cancel()
            stderrTask?.cancel()
            process = nil
            stdinPipe = nil
            setLiveHandles(process: nil, stdinPipe: nil)
            return
        }
        _ = try? await callRaw(method: "shutdown")
        try? stdinPipe?.fileHandleForWriting.close()
        for _ in 0..<4 where proc.isRunning {
            try? await Task.sleep(for: .milliseconds(40))
        }
        if proc.isRunning {
            proc.terminate()
        }
        stdoutTask?.cancel()
        stderrTask?.cancel()
        process = nil
        stdinPipe = nil
        setLiveHandles(process: nil, stdinPipe: nil)
        failPending(reason: "Backend shutdown")
    }
}
