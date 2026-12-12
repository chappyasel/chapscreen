import CryptoKit
import Foundation
import Network

/// A minimal HTTP/1.1 server that serves static files from `webDir`, answers
/// a few JSON routes, and upgrades `/ws` to a WebSocket. Every callback runs on `queue`.
final class HTTPServer {
    let queue: DispatchQueue
    let webDir: URL
    var listener: NWListener?
    /// A new WebSocket and its query string ("thumb=1" asks for the small stream).
    var onWebSocket: ((WebSocket, String) -> Void)?
    var routes: [String: (@escaping (Data) -> Void) -> Void] = [:]
    /// A still of the screen for /peek.jpg: the query string in, then the JPEG or an error message out.
    var peek: ((String, @escaping (Data?, String?) -> Void) -> Void)?
    /// PNG app icons by bundle ID, served at /icon/<bundle ID>.png.
    var icons: ((String) -> Data?)?
    /// `Origin` values allowed to open the WebSocket. Clients that send no Origin (not browsers) are allowed.
    private var allowedOrigins: Set<String> = []
    /// `Host` values allowed on any request, which blocks DNS-rebinding pages.
    private var allowedHosts: Set<String> = []

    init(queue: DispatchQueue, webDir: URL) {
        self.queue = queue
        self.webDir = webDir
    }

    func allow(origins: [String], port: UInt16) {
        let local = ["http://127.0.0.1:\(port)", "http://localhost:\(port)"]
        for o in local + origins {
            let origin = o.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            allowedOrigins.insert(origin)
            if let url = URL(string: origin), let host = url.host {
                allowedHosts.insert(host)
                if let p = url.port { allowedHosts.insert("\(host):\(p)") }
            }
        }
    }

    func start(host: String, port: UInt16) throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true // small input and ping messages shouldn't wait on Nagle
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        let nwPort = NWEndpoint.Port(rawValue: port)!
        let listener: NWListener
        if host == "0.0.0.0" {
            listener = try NWListener(using: params, on: nwPort)
        } else {
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
            listener = try NWListener(using: params)
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.stateUpdateHandler = { state in log("listener \(host):\(port) \(state)") }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        readHeader(c, buffer: Data())
    }

    private func readHeader(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
                self.handle(c, head: head, rest: Data(buf[end.upperBound...]))
            } else if error != nil || done || buf.count > 65536 {
                c.cancel()
            } else {
                self.readHeader(c, buffer: buf)
            }
        }
    }

    private func handle(_ c: NWConnection, head: String, rest: Data) {
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ")
        guard requestLine.count >= 2 else { c.cancel(); return }
        let method = requestLine[0]
        let target = requestLine[1].split(separator: "?", maxSplits: 1)
        let path = target.first.map(String.init) ?? "/"
        let query = target.count > 1 ? String(target[1]) : ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        let host = headers["host"]?.lowercased() ?? ""
        guard allowedHosts.contains(host) else {
            log("rejected request for host \(host)")
            respond(c, status: "421 Misdirected Request", type: "text/plain", body: Data("unknown host\n".utf8))
            return
        }

        if headers["upgrade"]?.lowercased() == "websocket", let key = headers["sec-websocket-key"] {
            if let origin = headers["origin"]?.lowercased(), !allowedOrigins.contains(origin) {
                log("rejected WebSocket from origin \(origin)")
                respond(c, status: "403 Forbidden", type: "text/plain", body: Data("origin not allowed\n".utf8))
                return
            }
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n"
            c.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
            let ws = WebSocket(connection: c, initial: rest)
            onWebSocket?(ws, query)
            ws.start()
            return
        }

        guard method == "GET" else {
            respond(c, status: "405 Method Not Allowed", type: "text/plain", body: Data("method not allowed\n".utf8))
            return
        }
        if let route = routes[path] {
            route { body in self.queue.async { self.respond(c, status: "200 OK", type: "application/json", body: body) } }
            return
        }
        if path == "/peek.jpg", let peek {
            peek(query) { jpeg, error in
                self.queue.async {
                    if let jpeg {
                        self.respond(c, status: "200 OK", type: "image/jpeg", body: jpeg)
                    } else {
                        self.respond(c, status: "503 Service Unavailable", type: "text/plain", body: Data(((error ?? "no image") + "\n").utf8))
                    }
                }
            }
            return
        }
        if path.hasPrefix("/icon/"), path.hasSuffix(".png"), let icons {
            if let png = icons(String(path.dropFirst(6).dropLast(4))) {
                respond(c, status: "200 OK", type: "image/png", body: png, cache: "max-age=86400")
            } else {
                respond(c, status: "404 Not Found", type: "text/plain", body: Data("no icon\n".utf8))
            }
            return
        }
        serveFile(c, name: path == "/" ? "index.html" : String(path.dropFirst()))
    }

    private func serveFile(_ c: NWConnection, name: String) {
        guard !name.contains(".."), !name.contains("/"),
              let body = try? Data(contentsOf: webDir.appendingPathComponent(name))
        else {
            respond(c, status: "404 Not Found", type: "text/plain", body: Data("not found\n".utf8))
            return
        }
        let types = ["html": "text/html; charset=utf-8", "js": "text/javascript", "css": "text/css",
                     "png": "image/png", "svg": "image/svg+xml", "json": "application/json",
                     "webmanifest": "application/manifest+json"]
        let ext = (name as NSString).pathExtension
        respond(c, status: "200 OK", type: types[ext] ?? "application/octet-stream", body: body)
    }

    private func respond(_ c: NWConnection, status: String, type: String, body: Data, cache: String = "no-store") {
        var data = Data(("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: \(cache)\r\nConnection: close\r\n\r\n").utf8)
        data.append(body)
        c.send(content: data, completion: .contentProcessed { _ in c.cancel() })
    }
}

/// Server side of a WebSocket. Handles text, ping and close frames from the client.
/// All methods must be called on the connection's queue.
final class WebSocket {
    let connection: NWConnection
    private var buffer: Data
    private(set) var closed = false
    /// Frames handed to the connection whose send hasn't completed yet.
    private(set) var inflight = 0
    var onText: ((String) -> Void)?
    var onClose: (() -> Void)?

    init(connection: NWConnection, initial: Data) {
        self.connection = connection
        self.buffer = initial
    }

    func start() {
        parse()
        receive()
    }

    func sendText(_ text: String) { send(opcode: 1, payload: Data(text.utf8)) }
    func sendBinary(_ data: Data) { send(opcode: 2, payload: data) }

    func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, !self.closed else { return }
            if let data {
                self.buffer.append(data)
                self.parse()
            }
            if done || error != nil { self.close() } else if !self.closed { self.receive() }
        }
    }

    private func parse() {
        while !closed && buffer.count >= 2 {
            let head = [UInt8](buffer.prefix(14))
            let opcode = head[0] & 0x0F
            let masked = head[1] & 0x80 != 0
            var length = Int(head[1] & 0x7F)
            var offset = 2
            if length == 126 {
                guard head.count >= 4 else { return }
                length = Int(head[2]) << 8 | Int(head[3])
                offset = 4
            } else if length == 127 {
                guard head.count >= 10 else { return }
                length = head[2..<10].reduce(0) { $0 << 8 | Int($1) }
                offset = 10
            }
            var mask: [UInt8] = []
            if masked {
                guard head.count >= offset + 4 else { return }
                mask = Array(head[offset..<offset + 4])
                offset += 4
            }
            guard buffer.count >= offset + length else { return }
            let start = buffer.startIndex + offset
            var payload = [UInt8](buffer[start..<start + length])
            if masked { for i in payload.indices { payload[i] ^= mask[i & 3] } }
            buffer = Data(buffer[(start + length)...])

            switch opcode {
            case 1: onText?(String(decoding: payload, as: UTF8.self))
            case 8:
                // Echo the close frame so the client sees a clean close, then hang up.
                send(opcode: 8, payload: Data(payload.prefix(2)))
                closed = true
                let c = connection
                connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
                onClose?()
            case 9: send(opcode: 10, payload: Data(payload))
            default: break
            }
        }
    }

    private func send(opcode: UInt8, payload: Data) {
        guard !closed else { return }
        var frame = Data([0x80 | opcode])
        let n = payload.count
        if n < 126 {
            frame.append(UInt8(n))
        } else if n < 65536 {
            frame.append(contentsOf: [126, UInt8(n >> 8), UInt8(n & 0xFF)])
        } else {
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { frame.append(UInt8((n >> shift) & 0xFF)) }
        }
        frame.append(payload)
        inflight += 1
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.inflight -= 1
            if error != nil { self.close() }
        })
    }
}
