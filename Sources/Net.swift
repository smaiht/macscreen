import Foundation
import Network
import CryptoKit

/// Tiny HTTP server on 127.0.0.1: serves files from web/ and upgrades /ws to a WebSocket.
final class HTTPServer {
    let port: UInt16
    let webDir: URL
    let q: DispatchQueue
    var onWebSocket: ((WSConn) -> Void)?
    var onReady: (() -> Void)?          // the port is ours: only now start capture and the tunnel
    private var listener: NWListener?

    init(port: UInt16, webDir: URL, queue: DispatchQueue) {
        self.port = port
        self.webDir = webDir
        self.q = queue
    }

    func start() throws {
        let params = NWParameters.tcp
        (params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        guard let p = NWEndpoint.Port(rawValue: port) else { throw NSError(domain: "macscreen", code: 1) }
        // bound to 127.0.0.1 itself, not to every address (lsof showed *:8787): from outside the Mac the page
        // is reachable only through the ssh tunnel
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: p)
        let l = try NWListener(using: params)
        // a second copy (launched twice) must exit before it touches capture or the tunnel:
        // its ssh would otherwise kick out the running copy's tunnel
        l.stateUpdateHandler = { [weak self, port] st in
            switch st {
            case .ready: self?.onReady?(); self?.onReady = nil
            case .failed(let e): log("сервер: порт \(port) недоступен: \(e)"); exit(1)
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            HTTPConn(conn: c, server: self).start()
        }
        l.start(queue: q)
        listener = l
    }

    func file(_ path: String) -> (Data, String)? {
        var p = path
        if p == "/" || p.isEmpty { p = "/index.html" }
        if p.contains("..") { return nil }
        let url = webDir.appendingPathComponent(String(p.dropFirst()))
        guard let d = try? Data(contentsOf: url) else { return nil }
        let types = ["html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8",
                     "css": "text/css", "png": "image/png", "svg": "image/svg+xml",
                     "json": "application/json", "webmanifest": "application/manifest+json"]
        return (d, types[url.pathExtension.lowercased()] ?? "application/octet-stream")
    }
}

private final class HTTPConn {
    let conn: NWConnection
    let server: HTTPServer
    private var buf = [UInt8]()

    init(conn: NWConnection, server: HTTPServer) {
        self.conn = conn
        self.server = server
    }

    func start() {
        conn.start(queue: server.q)
        read()
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, err in
            if let data { buf.append(contentsOf: data) }
            if let end = headerEnd() { handle(end); return }
            if done || err != nil || buf.count > 32768 { conn.cancel(); return }
            read()
        }
    }

    private func headerEnd() -> Int? {
        guard buf.count >= 4 else { return nil }
        for i in 0...(buf.count - 4) where buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10 {
            return i + 4
        }
        return nil
    }

    private func handle(_ headerLen: Int) {
        let head = String(decoding: buf[0..<headerLen], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let req = lines.removeFirst().split(separator: " ")
        guard req.count >= 2 else { conn.cancel(); return }
        let method = String(req[0])
        let path = String(req[1].split(separator: "?", maxSplits: 1).first ?? "/")
        var h = [String: String]()
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            h[l[..<c].trimmingCharacters(in: .whitespaces).lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }

        if path == "/ws", h["upgrade"]?.lowercased() == "websocket", let key = h["sec-websocket-key"] {
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
                .base64EncodedString()
            let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in })
            let ws = WSConn(conn: conn, queue: server.q, initial: Array(buf[headerLen...]))
            server.onWebSocket?(ws)
            return
        }
        if path == "/health" { respond(200, "text/plain", Data("ok\n".utf8), method == "HEAD"); return }
        guard method == "GET" || method == "HEAD", let (data, type) = server.file(path) else {
            respond(404, "text/plain", Data("not found\n".utf8), false)
            return
        }
        respond(200, type, data, method == "HEAD")
    }

    private func respond(_ code: Int, _ type: String, _ body: Data, _ headOnly: Bool) {
        var d = Data("HTTP/1.1 \(code) \(code == 200 ? "OK" : "Not Found")\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        if !headOnly { d.append(body) }
        conn.send(content: d, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [conn] _ in
            conn.cancel()
        })
    }
}

/// Minimal WebSocket (RFC 6455) server side on top of an NWConnection.
final class WSConn {
    let conn: NWConnection
    let q: DispatchQueue
    var onText: ((String) -> Void)?
    var onClose: (() -> Void)?
    private(set) var closed = false
    private(set) var closeReason = ""         // for the log: who hung up and why
    private(set) var pendingBytes = 0
    /// Largest message accepted. Before the password it only has to fit the auth message, so a stranger can't
    /// make the Mac buffer megabytes; Streamer raises it after a successful login.
    var maxMessage = 64 << 10
    private var rx: [UInt8]
    private var frag = [UInt8]()
    private var fragOp: UInt8 = 0

    init(conn: NWConnection, queue: DispatchQueue, initial: [UInt8]) {
        self.conn = conn
        self.q = queue
        self.rx = initial
    }

    func start() {
        parse()
        if !closed { read() }
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, done, err in
            guard !closed else { return }
            if let data { rx.append(contentsOf: data) }
            parse()
            if let err { close("ошибка сети: \(err)"); return }
            if done { close("соединение оборвалось"); return }
            if !closed { read() }
        }
    }

    private func parse() {
        while !closed && rx.count >= 2 {
            let b0 = rx[0], b1 = rx[1]
            let fin = b0 & 0x80 != 0, op = b0 & 0x0F, masked = b1 & 0x80 != 0
            var len = Int(b1 & 0x7F), i = 2
            if len == 126 {
                guard rx.count >= 4 else { return }
                len = Int(rx[2]) << 8 | Int(rx[3]); i = 4
            } else if len == 127 {
                guard rx.count >= 10 else { return }
                len = 0
                for k in 2..<10 { len = len << 8 | Int(rx[k]) }
                i = 10
            }
            // len < 0: a 64-bit length with the top bit set — it used to crash the range below.
            // Continuation frames count together with what is already collected.
            guard len >= 0, (op == 0 ? frag.count : 0) + len <= maxMessage else {
                close("слишком большое сообщение")
                return
            }
            var mask = [UInt8](repeating: 0, count: 4)
            if masked {
                guard rx.count >= i + 4 else { return }
                for k in 0..<4 { mask[k] = rx[i + k] }
                i += 4
            }
            guard rx.count >= i + len else { return }
            var p = Array(rx[i..<(i + len)])
            if masked { for k in 0..<p.count { p[k] ^= mask[k & 3] } }
            rx.removeFirst(i + len)
            frame(fin, op, p)
        }
    }

    private func frame(_ fin: Bool, _ op: UInt8, _ p: [UInt8]) {
        switch op {
        case 0x0:
            frag += p
            if fin { deliver(fragOp, frag); frag = [] }
        case 0x1, 0x2:
            if fin { deliver(op, p) } else { fragOp = op; frag = p }
        case 0x8:
            close(saying: nil, "страница закрыла соединение")
        case 0x9:
            send(op: 0xA, Data(p))
        default:
            break
        }
    }

    private func deliver(_ op: UInt8, _ p: [UInt8]) {
        if op == 0x1 { onText?(String(decoding: p, as: UTF8.self)) }
    }

    func send(op: UInt8 = 0x2, _ payload: Data, then: (() -> Void)? = nil) {
        guard !closed else { return }
        var d = Data(capacity: payload.count + 10)
        d.append(0x80 | op)
        let n = payload.count
        if n < 126 {
            d.append(UInt8(n))
        } else if n < 65536 {
            d.append(126); d.append(UInt8(n >> 8)); d.append(UInt8(n & 0xFF))
        } else {
            d.append(127)
            for k in (0..<8).reversed() { d.append(UInt8((n >> (k * 8)) & 0xFF)) }
        }
        d.append(payload)
        let c = d.count
        pendingBytes += c
        conn.send(content: d, completion: .contentProcessed { [weak self] err in
            then?()
            guard let self else { return }
            self.pendingBytes -= c
            if let err { self.close("ошибка отправки: \(err)") }
        })
    }

    func sendJSON(_ o: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: o) { send(op: 0x1, d) }
    }

    /// Hang up right away (the peer is gone or misbehaves).
    func close(_ reason: String = "") {
        guard !closed else { return }
        closeReason = reason
        conn.cancel()
        markClosed()
    }

    /// Hang up politely: the last message (why), a close frame, and only then the connection —
    /// cancelling at once would drop them, and the page would just see a broken socket and reconnect.
    func close(saying last: [String: Any]?, _ reason: String = "") {
        guard !closed else { return }
        closeReason = reason
        if let last { sendJSON(last) }
        let conn = self.conn
        send(op: 0x8, Data()) { conn.cancel() }
        q.asyncAfter(deadline: .now() + 2) { conn.cancel() }   // in case the peer never takes it
        markClosed()
    }

    private func markClosed() {
        closed = true
        let cb = onClose
        onClose = nil
        onText = nil
        cb?()
    }
}
