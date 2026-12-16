import Foundation
import Network
import CryptoKit

struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
}

struct HTTPResponse {
    let code: Int
    let contentType: String
    let body: Data
    let headers: [String: String]

    init(code: Int, contentType: String, body: Data, headers: [String: String] = [:]) {
        self.code = code
        self.contentType = contentType
        self.body = body
        self.headers = headers
    }

    static func json(_ code: Int, _ obj: [String: Any], headers: [String: String] = [:]) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{\"ok\":false}".utf8)
        return HTTPResponse(code: code, contentType: "application/json; charset=utf-8", body: data, headers: headers)
    }

    static func text(_ code: Int, _ s: String, headers: [String: String] = [:]) -> HTTPResponse {
        HTTPResponse(code: code, contentType: "text/plain; charset=utf-8", body: Data(s.utf8), headers: headers)
    }

    static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Error"
        }
    }
}

/// Tiny HTTP server on 127.0.0.1: serves files from web/, `/health`, `/api/*`, and upgrades `/ws` to a WebSocket.
final class HTTPServer {
    let port: UInt16
    let webDir: URL
    private let webDirResolved: String
    let q: DispatchQueue
    var onWebSocket: ((WSConn) -> Void)?
    var onAPI: ((HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void)?
    var onReady: (() -> Void)?          // the port is ours: only now start capture and the tunnel
    private var listener: NWListener?

    init(port: UInt16, webDir: URL, queue: DispatchQueue) {
        self.port = port
        self.webDir = webDir
        self.webDirResolved = webDir.resolvingSymlinksInPath().standardizedFileURL.path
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
        var p = path.removingPercentEncoding ?? path
        if p == "/" || p.isEmpty { p = "/index.html" }
        while p.hasPrefix("/") { p.removeFirst() }
        if p.isEmpty || p.contains("..") { return nil }
        let url = webDir.appendingPathComponent(p).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(webDirResolved + "/") else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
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
    private var headerLen: Int?
    private var method = ""
    private var path = "/"
    private var query = [String: String]()
    private var headers = [String: String]()
    private var contentLength = 0
    private var chunked = false
    private var handled = false
    private var timeoutTimer: DispatchSourceTimer?

    private static let maxHeaderBytes = 32 << 10
    private static let maxBodyBytes = 1 << 20    // 1 MB (matches nginx default)

    init(conn: NWConnection, server: HTTPServer) {
        self.conn = conn
        self.server = server
    }

    func start() {
        conn.start(queue: server.q)
        let t = DispatchSource.makeTimerSource(queue: server.q)
        t.schedule(deadline: .now() + 15)
        t.setEventHandler { [weak self] in
            guard let self, !self.handled else { return }
            self.handled = true
            self.conn.cancel()
        }
        t.resume()
        timeoutTimer = t
        read()
    }

    private func cancelTimer() {
        timeoutTimer?.cancel()
        timeoutTimer = nil
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, err in
            guard !handled else { return }
            if let data { buf.append(contentsOf: data) }
            if headerLen == nil {
                if let end = headerEnd() {
                    if !parseHeaders(end) { return }
                } else {
                    if done || err != nil || buf.count > Self.maxHeaderBytes {
                        finishCancel()
                        return
                    }
                    read()
                    return
                }
            }
            guard let hLen = headerLen else { return }
            if chunked {
                if buf.count - hLen > Self.maxBodyBytes + 65536 {
                    sendResponse(.json(413, ["ok": false, "error": "payload too large"]), headOnly: false)
                    return
                }
                switch decodeChunked(buf[hLen...]) {
                case .complete(let body):
                    dispatchRequest(body)
                    return
                case .tooLarge:
                    sendResponse(.json(413, ["ok": false, "error": "payload too large"]), headOnly: false)
                    return
                case .invalid:
                    sendResponse(.json(400, ["ok": false, "error": "malformed chunked body"]), headOnly: false)
                    return
                case .incomplete:
                    if done || err != nil { finishCancel(); return }
                    read()
                    return
                }
            } else {
                let have = buf.count - hLen
                if have >= contentLength {
                    let body = contentLength > 0 ? Data(buf[hLen..<(hLen + contentLength)]) : Data()
                    dispatchRequest(body)
                    return
                }
                if done || err != nil { finishCancel(); return }
                read()
            }
        }
    }

    private func finishCancel() {
        handled = true
        cancelTimer()
        conn.cancel()
    }

    private func headerEnd() -> Int? {
        guard buf.count >= 4 else { return nil }
        for i in 0...(buf.count - 4) where buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10 {
            return i + 4
        }
        return nil
    }

    /// Returns false if the connection was already upgraded, responded to, or cancelled.
    private func parseHeaders(_ hLen: Int) -> Bool {
        let head = String(decoding: buf[0..<hLen], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let req = lines.removeFirst().split(separator: " ")
        guard req.count >= 2 else { finishCancel(); return false }
        method = String(req[0]).uppercased()
        let rawTarget = String(req[1])
        let parts = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        path = String(parts[0])
        if parts.count == 2 {
            query = parseQuery(String(parts[1]))
        }
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers[l[..<c].trimmingCharacters(in: .whitespaces).lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }

        // WebSocket upgrade happens immediately without waiting for a body.
        if path == "/ws", headers["upgrade"]?.lowercased() == "websocket", let key = headers["sec-websocket-key"] {
            handled = true
            cancelTimer()
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
                .base64EncodedString()
            let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in })
            let ws = WSConn(conn: conn, queue: server.q, initial: Array(buf[hLen...]))
            server.onWebSocket?(ws)
            return false
        }

        if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            chunked = true
        } else if let clStr = headers["content-length"] {
            guard let cl = Int(clStr), cl >= 0 else {
                sendResponse(.json(400, ["ok": false, "error": "invalid content-length"]), headOnly: false)
                return false
            }
            guard cl <= Self.maxBodyBytes else {
                sendResponse(.json(413, ["ok": false, "error": "payload too large"]), headOnly: false)
                return false
            }
            contentLength = cl
        }
        headerLen = hLen
        return true
    }

    private func dispatchRequest(_ body: Data) {
        handled = true
        cancelTimer()
        if path == "/health" {
            sendResponse(.text(200, "ok\n"), headOnly: method == "HEAD")
            return
        }
        if path.hasPrefix("/api/"), let onAPI = server.onAPI {
            let req = HTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
            let headOnly = (method == "HEAD")
            // Keep HTTPConn alive until the async API handler replies.
            onAPI(req) { [self] resp in
                server.q.async { self.sendResponse(resp, headOnly: headOnly) }
            }
            return
        }
        guard method == "GET" || method == "HEAD", let (data, type) = server.file(path) else {
            sendResponse(.text(404, "not found\n"), headOnly: method == "HEAD")
            return
        }
        sendResponse(HTTPResponse(code: 200, contentType: type, body: data), headOnly: method == "HEAD")
    }

    private func sendResponse(_ r: HTTPResponse, headOnly: Bool) {
        handled = true
        cancelTimer()
        var head = "HTTP/1.1 \(r.code) \(HTTPResponse.reason(r.code))\r\n"
        head += "Content-Type: \(r.contentType)\r\n"
        head += "Content-Length: \(r.body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n"
        for (k, v) in r.headers {
            head += "\(k): \(v)\r\n"
        }
        head += "\r\n"
        var d = Data(head.utf8)
        if !headOnly { d.append(r.body) }
        conn.send(content: d, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [conn] _ in
            conn.cancel()
        })
    }

    private func parseQuery(_ q: String) -> [String: String] {
        var out = [String: String]()
        for pair in q.split(separator: "&") where !pair.isEmpty {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawK = String(kv[0]).replacingOccurrences(of: "+", with: " ")
            let rawV = kv.count == 2 ? String(kv[1]).replacingOccurrences(of: "+", with: " ") : ""
            let k = rawK.removingPercentEncoding ?? rawK
            let v = rawV.removingPercentEncoding ?? rawV
            out[k] = v
        }
        return out
    }

    private enum ChunkResult { case incomplete, complete(Data), tooLarge, invalid }

    private func decodeChunked(_ slice: ArraySlice<UInt8>) -> ChunkResult {
        var out = Data()
        var idx = slice.startIndex
        let end = slice.endIndex
        while true {
            // find \r\n for chunk size line
            var lineEnd: Int?
            var j = idx
            while j + 1 < end {
                if slice[j] == 13 && slice[j + 1] == 10 { lineEnd = j; break }
                j += 1
            }
            guard let le = lineEnd else { return .incomplete }
            let sizeStr = String(decoding: slice[idx..<le], as: UTF8.self)
                .split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(sizeStr, radix: 16), chunkSize >= 0 else { return .invalid }
            let dataStart = le + 2
            if chunkSize == 0 {
                // trailing CRLF after last chunk
                guard dataStart + 2 <= end else { return .incomplete }
                return .complete(out)
            }
            if out.count + chunkSize > Self.maxBodyBytes { return .tooLarge }
            guard dataStart + chunkSize + 2 <= end else { return .incomplete }
            guard slice[dataStart + chunkSize] == 13 && slice[dataStart + chunkSize + 1] == 10 else { return .invalid }
            out.append(contentsOf: slice[dataStart..<(dataStart + chunkSize)])
            idx = dataStart + chunkSize + 2
        }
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
            if let data {
                rx.append(contentsOf: data)
                if rx.count > maxMessage + 64 {
                    // Protect memory before a huge/malformed frame finishes parsing
                    parse()
                    if !closed && rx.count > maxMessage + 64 {
                        close("слишком большое сообщение")
                        return
                    }
                }
            }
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
            // RFC 6455: control frames (0x8..0xF) must not be fragmented and payload <= 125 bytes.
            if op >= 0x8 && (!fin || len > 125 || len < 0) {
                close("некорректный управляющий кадр")
                return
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
            guard fragOp != 0 else { close("неожиданный continuation-кадр"); return }
            frag += p
            if fin {
                let fop = fragOp, payload = frag
                fragOp = 0; frag = []
                deliver(fop, payload)
            }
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
