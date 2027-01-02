import Darwin
import Foundation
import Grain

/// One bounded newline reader and one request in flight. The reader stays
/// independent of the renderer so Cancel and EOF can reach the active task.
@MainActor final class MCP {
    private static let modern = "2026-07-28"
    private static let legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private static let prefix = "io.modelcontextprotocol/"
    private static var identity: [String: String] {
        ["name": "flowstate", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.19.0"]
    }
    private static var capabilities: [String: [String: Bool]] { ["tools": [:]] }

    private enum ID: Equatable {
        case number(Int), text(String)
        init?(_ value: Any?) {
            if let text = value as? String { self = .text(text) }
            else if let value, let number = EditValues.number(value), let integer = Int(exactly: number) { self = .number(integer) }
            else { return nil }
        }
        var wire: Any {
            switch self {
            case .number(let id): id
            case .text(let id): id
            }
        }
    }

    private let tools: MCPPhotos
    private var active: (id: ID, task: Task<Void, Never>)?
    private var legacyStarted = false
    private var legacyReady = false
    private var outputClosed = false

    init(_ arguments: Arguments) throws {
        guard arguments.paths.isEmpty, let photos = arguments.file("--photos"), let export = arguments.file("--export") else {
            throw CommandError(.usage, "Supply --photos FOLDER and --export FOLDER.")
        }
        tools = try MCPPhotos(photos: photos, export: export, names: arguments["--names"] != nil,
                              savePresets: arguments["--save-presets"] != nil)
    }

    func run() async throws {
        signal(SIGPIPE, SIG_IGN)
        let flags = fcntl(STDOUT_FILENO, F_GETFL, 0)
        guard flags >= 0, fcntl(STDOUT_FILENO, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw Failure("Cannot configure MCP stdout.")
        }
        var input = MCPInput()
        while !outputClosed, let chunk = try await Self.readChunk() {
            for line in input.append(chunk) {
                if outputClosed { break }
                if let line { receive(line) }
                else { error(nil, -32600, "Message exceeds 64 KiB.") }
            }
        }
        outputClosed = true
        if let active {
            active.task.cancel()
            await active.task.value
        }
    }

    @concurrent nonisolated private static func readChunk() async throws -> Data? {
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = bytes.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count > 0 { return Data(bytes.prefix(count)) }
            if count == 0 { return nil }
            if errno != EINTR { throw Failure("Cannot read MCP stdin.") }
        }
    }

    private func receive(_ line: Data) {
        let json: Any
        do { json = try UniqueJSON.read(line) }
        catch let issue as UniqueJSON.Duplicate { return error(nil, -32600, issue.localizedDescription) }
        catch { return self.error(nil, -32700, "Invalid JSON.") }
        guard let request = json as? [String: Any], request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else {
            return error(nil, -32600, "Expected a JSON-RPC 2.0 request.")
        }
        let id = ID(request["id"])
        if id == nil, request["id"] != nil { return error(nil, -32600, "Expected a string or integer request ID.") }
        let params = request["params"] as? [String: Any] ?? [:]
        if request["params"] != nil, !(request["params"] is [String: Any]) {
            if let id { error(id, -32602, "Expected an object in params.") }
            return
        }
        if id == nil {
            if method == "notifications/initialized", legacyStarted { legacyReady = true }
            if method == "notifications/cancelled", let cancelled = ID(params["requestId"]), let active, active.id == cancelled {
                active.task.cancel()
            }
            return
        }
        guard let id else { return }
        if method == "initialize", (params["_meta"] as? [String: Any])?[Self.prefix + "protocolVersion"] == nil {
            guard !legacyStarted, let requested = params["protocolVersion"] as? String,
                  params["capabilities"] is [String: Any], params["clientInfo"] is [String: Any] else {
                return error(id, -32602, "Expected protocolVersion, capabilities and clientInfo on initialisation.")
            }
            legacyStarted = true
            let version = Self.legacy.contains(requested) ? requested : Self.legacy[0]
            return result(id, ["protocolVersion": version, "capabilities": Self.capabilities, "serverInfo": Self.identity], modern: false)
        }

        let meta = params["_meta"] as? [String: Any]
        let version = meta?[Self.prefix + "protocolVersion"] as? String
        let modern = version != nil || method == "server/discover" || !legacyReady
        if modern {
            guard let version, meta?[Self.prefix + "clientCapabilities"] is [String: Any] else {
                return error(id, -32602, "Send protocolVersion and clientCapabilities in _meta, or initialise a legacy connection.")
            }
            guard version == Self.modern else {
                return error(id, -32022, "Unsupported protocol version", data: ["supported": [Self.modern] + Self.legacy, "requested": version])
            }
        }

        switch method {
        case "server/discover":
            result(id, ["supportedVersions": [Self.modern], "capabilities": Self.capabilities, "ttlMs": 0, "cacheScope": "private"], modern: true)
        case "ping":
            result(id, [:], modern: modern, complete: false)
        case "tools/list":
            var response: [String: Any] = ["tools": tools.schemas]
            if modern { response.merge(["ttlMs": 0, "cacheScope": "private"]) { _, new in new } }
            result(id, response, modern: modern)
        case "tools/call":
            guard let name = params["name"] as? String,
                  params["arguments"] == nil || params["arguments"] is [String: Any] else {
                return error(id, -32602, "Supply a tool name and an arguments object.")
            }
            guard tools.hasTool(name) else {
                return error(id, -32602, name == "save_preset" ? "Start flowstate mcp with --save-presets to save presets." : "Unknown tool.")
            }
            guard active?.id != id else { return }
            guard active == nil else { return error(id, -32000, "One photo request is already running. Wait or cancel it.") }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let progress = ID(meta?["progressToken"])
            active = (id, Task {
                defer { active = nil }
                do {
                    var announced = false
                    let reply = try await tools.call(name, arguments) {
                        guard let progress, !announced, !Task.isCancelled else { return }
                        announced = true
                        send(["jsonrpc": "2.0", "method": "notifications/progress", "params": [
                            "progressToken": progress.wire, "progress": 1, "message": "Rendering photo.",
                        ]])
                    }
                    if !Task.isCancelled { result(id, reply, modern: modern) }
                } catch {
                    if !Task.isCancelled {
                        result(id, MCPPhotos.failed(error.localizedDescription), modern: modern)
                    }
                }
            })
        default:
            error(id, -32601, "Unknown method.")
        }
    }

    private func result(_ id: ID, _ payload: [String: Any], modern: Bool, complete: Bool = true) {
        var payload = payload
        if modern {
            if complete { payload["resultType"] = "complete" }
            payload["_meta"] = [Self.prefix + "serverInfo": Self.identity]
        }
        send(["jsonrpc": "2.0", "id": id.wire, "result": payload])
    }

    private func error(_ id: ID?, _ code: Int, _ message: String, data: [String: Any]? = nil) {
        var payload: [String: Any] = ["code": code, "message": message]
        payload["data"] = data
        send(["jsonrpc": "2.0", "id": id?.wire ?? NSNull(), "error": payload])
    }

    private func send(_ message: [String: Any]) {
        guard !outputClosed, var bytes = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]) else { return }
        bytes.append(10)
        let deadline = ContinuousClock.now + .seconds(2)
        let written = bytes.withUnsafeBytes { data in
            var offset = 0
            while offset < data.count {
                let count = Darwin.write(STDOUT_FILENO, data.baseAddress! + offset, data.count - offset)
                if count > 0 { offset += count; continue }
                if errno == EINTR { continue }
                guard errno == EAGAIN, ContinuousClock.now < deadline else { return false }
                var descriptor = pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0)
                _ = poll(&descriptor, 1, 50)
            }
            return true
        }
        if !written {
            outputClosed = true
            active?.task.cancel()
            // Wake stdin if the client stopped reading without closing it.
            exit(0)
        }
    }
}

private struct MCPInput {
    private static let limit = 64 * 1024
    private var line = Data()
    private var tooLong = false

    mutating func append(_ chunk: Data) -> [Data?] {
        var messages = [Data?]()
        for byte in chunk {
            if byte == 10 {
                if tooLong { messages.append(nil) }
                else if !line.isEmpty { messages.append(line) }
                line.removeAll(keepingCapacity: true)
                tooLong = false
            } else if !tooLong {
                if line.count == Self.limit { tooLong = true }
                else { line.append(byte) }
            }
        }
        return messages
    }
}
