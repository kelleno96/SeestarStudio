import Foundation
import Network

/// A Model Context Protocol server so an AI agent can talk to Seestar Studio: ask what's good tonight, read
/// and edit the plan, and (only when you allow it, confirming each time) drive the scope.
///
/// Streamable HTTP transport with plain JSON responses, on 127.0.0.1 only: `http://127.0.0.1:47860/mcp`.
/// Browsers are kept out by refusing any request that carries a non-local Origin.
@MainActor @Observable
final class AgentServer {
    static let defaultPort: UInt16 = 47860
    static var port: UInt16 {
        let p = UserDefaults.standard.integer(forKey: "agentPort")
        return p > 0 && p < 65536 ? UInt16(p) : defaultPort
    }
    static var url: String { "http://127.0.0.1:\(port)/mcp" }

    private(set) var running = false
    private(set) var error: String?
    private(set) var clientName: String?
    private(set) var lastCall: (tool: String, at: Date)?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private let queue = DispatchQueue(label: "agent-server")
    @ObservationIgnored let tools: AgentTools

    init(model: AppModel) { tools = AgentTools(model: model) }

    func start() {
        guard listener == nil else { return }
        error = nil
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.port)!)
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                guard let self else { conn.cancel(); return }
                let c = HTTPConnection(conn, queue: self.queue) { req in await self.handle(req) }
                c.start()
            }
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready: self.running = true; self.error = nil
                    case .failed(let e):
                        self.running = false
                        self.error = "Couldn't listen on port \(Self.port): \(e.localizedDescription)"
                        self.listener?.cancel(); self.listener = nil
                    case .cancelled: self.running = false
                    default: break
                    }
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            self.error = "Couldn't start: \(error.localizedDescription)"
        }
    }

    func stop() { listener?.cancel(); listener = nil; running = false }

    // MARK: HTTP

    private func handle(_ req: HTTPRequest) async -> HTTPResponse {
        // DNS-rebinding guard: a web page can reach 127.0.0.1, but its requests carry its Origin.
        if let origin = req.headers["origin"], !Self.isLocal(origin) {
            return .text(403, "Forbidden origin")
        }
        guard req.path == "/mcp" || req.path == "/" else { return .text(404, "Not found. The MCP endpoint is /mcp.") }
        switch req.method {
        case "POST": break
        case "GET", "DELETE": return HTTPResponse(status: 405, headers: ["Allow": "POST"], body: Data())
        default: return .text(405, "Method not allowed")
        }
        guard let json = try? JSONSerialization.jsonObject(with: req.body) else {
            return .json(200, Self.error(id: NSNull(), code: -32700, message: "Parse error"))
        }
        if let batch = json as? [[String: Any]] {
            var out = [[String: Any]]()
            for m in batch { if let r = await rpc(m) { out.append(r) } }
            return out.isEmpty ? HTTPResponse(status: 202, headers: [:], body: Data()) : .json(200, out)
        }
        guard let msg = json as? [String: Any] else {
            return .json(200, Self.error(id: NSNull(), code: -32600, message: "Invalid request"))
        }
        guard let r = await rpc(msg) else { return HTTPResponse(status: 202, headers: [:], body: Data()) }
        return .json(200, r)
    }

    nonisolated static func isLocal(_ origin: String) -> Bool {
        guard let host = URL(string: origin)?.host else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    // MARK: JSON-RPC

    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    /// One message; nil for notifications and responses (nothing to send back).
    private func rpc(_ m: [String: Any]) async -> [String: Any]? {
        guard let method = m["method"] as? String else { return nil }
        guard let id = m["id"], !(id is NSNull) else { return nil }        // a notification
        let params = m["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            if let info = params["clientInfo"] as? [String: Any] { clientName = info["name"] as? String }
            return Self.result(id: id, [
                "protocolVersion": Self.protocolVersions.contains(asked) ? asked : Self.protocolVersions[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "seestar-studio", "title": "Seestar Studio",
                               "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"],
                "instructions": AgentTools.instructions,
            ])
        case "ping":
            return Self.result(id: id, [:])
        case "tools/list":
            return Self.result(id: id, ["tools": tools.list()])
        case "tools/call":
            guard let name = params["name"] as? String else {
                return Self.error(id: id, code: -32602, message: "Missing tool name")
            }
            guard tools.has(name) else { return Self.error(id: id, code: -32602, message: "Unknown tool: \(name)") }
            lastCall = (name, Date())
            let args = params["arguments"] as? [String: Any] ?? [:]
            return Self.result(id: id, await tools.call(name, args))
        case "resources/list": return Self.result(id: id, ["resources": []])
        case "prompts/list": return Self.result(id: id, ["prompts": []])
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    static func result(id: Any, _ r: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": r] }
    static func error(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }
}

// MARK: - A minimal HTTP/1.1 server connection (one request, then close)

struct HTTPRequest: Sendable {
    var method: String
    var path: String
    var headers: [String: String]   // lowercased names
    var body: Data
}

struct HTTPResponse: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data

    static func text(_ status: Int, _ s: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(s.utf8))
    }
    static func json(_ status: Int, _ obj: Any) -> HTTPResponse {
        let d = (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: d)
    }
}

final class HTTPConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let queue: DispatchQueue
    private let handler: @Sendable (HTTPRequest) async -> HTTPResponse
    private var buffer = Data()
    private static let maxRequest = 4 << 20

    init(_ conn: NWConnection, queue: DispatchQueue, handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) {
        self.conn = conn; self.queue = queue; self.handler = handler
    }

    func start() {
        conn.start(queue: queue)
        receive()
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [self] data, _, done, err in
            if let data { buffer.append(data) }
            if let req = parse() {
                Task {
                    let resp = await handler(req)
                    send(resp)
                }
            } else if done || err != nil || buffer.count > Self.maxRequest {
                conn.cancel()
            } else {
                receive()
            }
        }
    }

    private func parse() -> HTTPRequest? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buffer[..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers = [String: String]()
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers[l[..<c].trimmingCharacters(in: .whitespaces).lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard buffer.count - bodyStart >= length else { return nil }
        let body = buffer[bodyStart..<(bodyStart + length)]
        let path = String(first[1]).split(separator: "?").first.map(String.init) ?? "/"
        return HTTPRequest(method: String(first[0]).uppercased(), path: path, headers: headers, body: Data(body))
    }

    private func send(_ r: HTTPResponse) {
        let reason = [200: "OK", 202: "Accepted", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed"][r.status] ?? "Status"
        var head = "HTTP/1.1 \(r.status) \(reason)\r\n"
        var h = r.headers
        h["Content-Length"] = "\(r.body.count)"
        h["Connection"] = "close"
        h["Cache-Control"] = "no-store"
        for (k, v) in h { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8); out.append(r.body)
        conn.send(content: out, completion: .contentProcessed { [conn] _ in conn.cancel() })
    }
}
