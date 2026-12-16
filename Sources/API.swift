import Foundation
import Darwin
import CryptoKit
import CoreImage
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

/// Authenticated HTTP API (`/api/*`) for AI agents and scripts over the same port and ssh tunnel:
/// - `GET  /api/status`     — screen size, scale, cursor position, viewer/capture state, host info
/// - `GET  /api/screenshot` — JPEG/PNG snapshot of the live screen (optional crop & maxWidth)
/// - `POST /api/exec`       — silent background shell execution (no Terminal window), timeout + full process-group kill
/// - `POST /api/input`      — single event or batch `steps` (same schema as WebSocket input, does not kick the phone viewer)
/// - `GET  /api/clipboard`  — read Mac clipboard text
/// - `POST /api/clipboard`  — write Mac clipboard text
final class API {
    private let passwordHash: SHA256.Digest
    private let streamer: Streamer
    private let input: Input
    private let execRunner: ExecRunner
    private let startedAt = Date()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let apiQ = DispatchQueue(label: "macscreen.api", qos: .userInitiated, attributes: .concurrent)
    private let imgQ = DispatchQueue(label: "macscreen.api.img", qos: .userInitiated, attributes: .concurrent)

    init(password: String, streamer: Streamer, input: Input, execRunner: ExecRunner) {
        self.passwordHash = SHA256.hash(data: Data(password.utf8))
        self.streamer = streamer
        self.input = input
        self.execRunner = execRunner
    }

    func handle(_ req: HTTPRequest, reply: @escaping (HTTPResponse) -> Void) {
        apiQ.async { [self] in
            guard isAuthorized(req) else {
                log("api: неверный пароль (\(req.method) \(req.path))")
                reply(.json(401, ["ok": false, "error": "unauthorized"], headers: ["WWW-Authenticate": "Bearer"]))
                return
            }
            switch (req.method, req.path) {
            case ("GET", "/api/status"), ("HEAD", "/api/status"):
                handleStatus(reply)
            case ("GET", "/api/screenshot"), ("HEAD", "/api/screenshot"):
                handleScreenshot(req, reply: reply)
            case ("POST", "/api/exec"):
                handleExec(req, reply: reply)
            case ("POST", "/api/input"):
                handleInput(req, reply: reply)
            case ("GET", "/api/clipboard"), ("HEAD", "/api/clipboard"):
                handleClipboardGet(reply)
            case ("POST", "/api/clipboard"):
                handleClipboardSet(req, reply: reply)
            default:
                if ["/api/status", "/api/screenshot", "/api/exec", "/api/input", "/api/clipboard"].contains(req.path) {
                    reply(.json(405, ["ok": false, "error": "method not allowed"]))
                } else {
                    reply(.json(404, ["ok": false, "error": "not found"]))
                }
            }
        }
    }

    private func isAuthorized(_ req: HTTPRequest) -> Bool {
        var token: String?
        if let auth = req.headers["authorization"] {
            let parts = auth.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            if parts.count == 2, parts[0].lowercased() == "bearer" {
                token = String(parts[1])
            }
        }
        if token == nil, let xp = req.headers["x-password"], !xp.isEmpty {
            token = xp
        }
        guard let token, !token.isEmpty else { return false }
        return SHA256.hash(data: Data(token.utf8)) == passwordHash
    }

    // MARK: /api/status

    private func handleStatus(_ reply: @escaping (HTTPResponse) -> Void) {
        streamer.statusSnapshot { [self] st in
            let (px, py) = input.pointer()
            reply(.json(200, [
                "ok": true,
                "width": st.width,
                "height": st.height,
                "scale": st.scale,
                "pointer": ["x": px, "y": py],
                "viewerConnected": st.viewerConnected,
                "captureReady": st.captureReady,
                "uptimeSec": Int(Date().timeIntervalSince(startedAt)),
                "hostname": ProcessInfo.processInfo.hostName,
                "user": NSUserName(),
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
            ]))
        }
    }

    // MARK: /api/screenshot

    private func handleScreenshot(_ req: HTTPRequest, reply: @escaping (HTTPResponse) -> Void) {
        let format = (req.query["format"] ?? "jpeg").lowercased()
        guard format == "jpeg" || format == "jpg" || format == "png" else {
            reply(.json(400, ["ok": false, "error": "unsupported format (use jpeg or png)"]))
            return
        }
        let quality = max(0.1, min(1.0, Double(req.query["quality"] ?? "") ?? 0.85))
        let maxW = Int(req.query["maxWidth"] ?? req.query["max_width"] ?? "")
        let cropX = Int(req.query["x"] ?? "")
        let cropY = Int(req.query["y"] ?? "")
        let cropW = Int(req.query["w"] ?? "")
        let cropH = Int(req.query["h"] ?? "")

        streamer.latestFrame(waitMs: 1500) { [weak self] pb, sw, sh, scale in
            guard let self else { return }
            guard let pb else {
                reply(.json(503, ["ok": false, "error": "no screen frame available yet"]))
                return
            }
            self.imgQ.async {
                var img = CIImage(cvPixelBuffer: pb)
                let fullW = Int(img.extent.width), fullH = Int(img.extent.height)
                if let cx = cropX, let cy = cropY, let cw = cropW, let ch = cropH, cw > 0, ch > 0 {
                    // API coordinates are top-left origin (same as macscreen video); CIImage is bottom-left origin.
                    let rx = max(0, min(cx, fullW - 1))
                    let ry = max(0, min(cy, fullH - 1))
                    let rw = max(1, min(cw, fullW - rx))
                    let rh = max(1, min(ch, fullH - ry))
                    let ciRect = CGRect(x: rx, y: fullH - ry - rh, width: rw, height: rh)
                    img = img.cropped(to: ciRect)
                }
                if let maxW, maxW >= 64, img.extent.width > CGFloat(maxW) {
                    let s = CGFloat(maxW) / img.extent.width
                    img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
                }
                let extent = img.extent.integral
                guard let cg = self.ciContext.createCGImage(img, from: extent) else {
                    reply(.json(500, ["ok": false, "error": "failed to render image"]))
                    return
                }
                let isPNG = (format == "png")
                let uti = (isPNG ? UTType.png : UTType.jpeg).identifier as CFString
                let out = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(out, uti, 1, nil) else {
                    reply(.json(500, ["ok": false, "error": "failed to create image encoder"]))
                    return
                }
                let opts: CFDictionary? = isPNG ? nil : [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
                CGImageDestinationAddImage(dest, cg, opts)
                guard CGImageDestinationFinalize(dest) else {
                    reply(.json(500, ["ok": false, "error": "failed to encode image"]))
                    return
                }
                let data = out as Data
                log("api: screenshot \(cg.width)×\(cg.height) \(isPNG ? "png" : "jpeg") (\(data.count / 1024) КБ)")
                reply(HTTPResponse(
                    code: 200,
                    contentType: isPNG ? "image/png" : "image/jpeg",
                    body: data,
                    headers: [
                        "X-Screen-Width": "\(sw)",
                        "X-Screen-Height": "\(sh)",
                        "X-Screen-Scale": String(format: "%.2f", scale),
                        "X-Image-Width": "\(cg.width)",
                        "X-Image-Height": "\(cg.height)",
                    ]
                ))
            }
        }
    }

    // MARK: /api/exec

    private func handleExec(_ req: HTTPRequest, reply: @escaping (HTTPResponse) -> Void) {
        guard let o = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
              let cmd = o["cmd"] as? String, !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            reply(.json(400, ["ok": false, "error": "expected JSON with non-empty 'cmd'"]))
            return
        }
        let timeout = max(1.0, min(300.0, (o["timeout"] as? NSNumber)?.doubleValue ?? 30.0))
        let shell = (o["shell"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        var cwd = (o["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.homeDirectoryForCurrentUser.path
        if cwd.hasPrefix("~/") {
            cwd = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(String(cwd.dropFirst(2))).path
        } else if cwd == "~" {
            cwd = FileManager.default.homeDirectoryForCurrentUser.path
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            reply(.json(400, ["ok": false, "error": "cwd does not exist or is not a directory"]))
            return
        }
        guard FileManager.default.isExecutableFile(atPath: shell) else {
            reply(.json(400, ["ok": false, "error": "shell is not executable"]))
            return
        }
        let stdinData = (o["stdin"] as? String).map { Data($0.utf8) }
        let extraEnv = (o["env"] as? [String: Any])?.compactMapValues { v -> String? in
            if let s = v as? String { return s }
            if let n = v as? NSNumber { return n.stringValue }
            return nil
        }

        execRunner.run(cmd: cmd, shell: shell, cwd: cwd, timeout: timeout, stdinData: stdinData, extraEnv: extraEnv) { res in
            log("api: exec (\(cmd.count) симв.) → код \(res.exitCode)\(res.timedOut ? " [timeout]" : "") (\(res.durationMs) мс)")
            var payload: [String: Any] = [
                "ok": res.spawnError == nil && res.exitCode == 0 && !res.timedOut,
                "exitCode": res.exitCode,
                "stdout": res.stdout,
                "stderr": res.stderr,
                "timedOut": res.timedOut,
                "truncated": res.truncated,
                "durationMs": res.durationMs,
            ]
            if let err = res.spawnError { payload["error"] = err }
            reply(.json(res.spawnError == nil ? 200 : 500, payload))
        }
    }

    // MARK: /api/input

    private func handleInput(_ req: HTTPRequest, reply: @escaping (HTTPResponse) -> Void) {
        guard let o = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
            reply(.json(400, ["ok": false, "error": "expected JSON object"]))
            return
        }
        let steps: [[String: Any]]
        if let arr = o["steps"] as? [[String: Any]] {
            steps = arr
        } else if o["t"] is String {
            steps = [o]
        } else {
            reply(.json(400, ["ok": false, "error": "expected 't' or 'steps' array"]))
            return
        }
        guard !steps.isEmpty, steps.count <= 100 else {
            reply(.json(400, ["ok": false, "error": "steps count must be 1..100"]))
            return
        }
        streamer.dispatchInputSteps(steps) { executed in
            reply(.json(200, ["ok": true, "executed": executed]))
        }
    }

    // MARK: /api/clipboard

    private func handleClipboardGet(_ reply: @escaping (HTTPResponse) -> Void) {
        let text = input.readClipboard()
        reply(.json(200, ["ok": true, "text": text]))
    }

    private func handleClipboardSet(_ req: HTTPRequest, reply: @escaping (HTTPResponse) -> Void) {
        guard let o = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
              let text = o["text"] as? String else {
            reply(.json(400, ["ok": false, "error": "expected JSON with 'text'"]))
            return
        }
        input.writeClipboard(text)
        log("api: clipboard записано \(text.count) симв.")
        reply(.json(200, ["ok": true, "length": text.count]))
    }
}

// MARK: - Background shell executor (posix_spawn + own process group + concurrent pipe drain)

struct ExecResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
    let truncated: Bool
    let durationMs: Int
    let spawnError: String?
}

final class ExecRunner {
    private let runQ = DispatchQueue(label: "macscreen.exec", qos: .userInitiated, attributes: .concurrent)
    private let ioQ = DispatchQueue(label: "macscreen.exec.io", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var activePids = Set<pid_t>()
    private let maxOutputBytes = 1 << 20    // 1 MB per stream

    /// Kill every running background command's entire process group on macscreen shutdown.
    func stopAll() {
        lock.lock()
        let pids = Array(activePids)
        lock.unlock()
        for pid in pids {
            kill(-pid, SIGTERM)
        }
        if !pids.isEmpty {
            usleep(150_000)
            for pid in pids { kill(-pid, SIGKILL) }
        }
    }

    func run(cmd: String, shell: String, cwd: String, timeout: Double, stdinData: Data?,
             extraEnv: [String: String]?, completion: @escaping (ExecResult) -> Void) {
        runQ.async { [self] in
            let t0 = Date()
            var outPipe: [Int32] = [-1, -1]
            var errPipe: [Int32] = [-1, -1]
            var inPipe: [Int32] = [-1, -1]
            guard Darwin.pipe(&outPipe) == 0 else {
                completion(ExecResult(exitCode: -1, stdout: "", stderr: "", timedOut: false, truncated: false, durationMs: 0, spawnError: "pipe(stdout) failed"))
                return
            }
            guard Darwin.pipe(&errPipe) == 0 else {
                close(outPipe[0]); close(outPipe[1])
                completion(ExecResult(exitCode: -1, stdout: "", stderr: "", timedOut: false, truncated: false, durationMs: 0, spawnError: "pipe(stderr) failed"))
                return
            }
            let hasStdin = stdinData != nil
            if hasStdin, Darwin.pipe(&inPipe) != 0 {
                close(outPipe[0]); close(outPipe[1]); close(errPipe[0]); close(errPipe[1])
                completion(ExecResult(exitCode: -1, stdout: "", stderr: "", timedOut: false, truncated: false, durationMs: 0, spawnError: "pipe(stdin) failed"))
                return
            }

            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }

            if hasStdin {
                posix_spawn_file_actions_adddup2(&actions, inPipe[0], STDIN_FILENO)
            } else {
                posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
            }
            posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO)
            if #available(macOS 26.0, *) {
                posix_spawn_file_actions_addchdir(&actions, cwd)
            } else {
                posix_spawn_file_actions_addchdir_np(&actions, cwd)
            }

            var attr: posix_spawnattr_t?
            posix_spawnattr_init(&attr)
            defer { posix_spawnattr_destroy(&attr) }

            // Own process group (pgid = pid) so timeout/exit kills every descendant,
            // close all parent FDs (sockets, log file), and reset ignored signals (SIGINT/SIGTERM/SIGHUP) to SIG_DFL.
            let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)
            posix_spawnattr_setflags(&attr, flags)
            posix_spawnattr_setpgroup(&attr, 0)
            var sigdef = sigset_t()
            sigemptyset(&sigdef)
            sigaddset(&sigdef, SIGINT)
            sigaddset(&sigdef, SIGTERM)
            sigaddset(&sigdef, SIGHUP)
            sigaddset(&sigdef, SIGPIPE)
            posix_spawnattr_setsigdefault(&attr, &sigdef)

            // Build environment with a sane PATH (Finder/double-click launches often strip /opt/homebrew/bin).
            var envDict = ProcessInfo.processInfo.environment
            let stdPaths = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            var curPaths = (envDict["PATH"] ?? "").split(separator: ":").map(String.init)
            for p in stdPaths where !curPaths.contains(p) { curPaths.append(p) }
            envDict["PATH"] = curPaths.joined(separator: ":")
            if envDict["HOME"] == nil { envDict["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path }
            if envDict["LANG"] == nil { envDict["LANG"] = "en_US.UTF-8" }
            if let extraEnv { for (k, v) in extraEnv { envDict[k] = v } }

            let argvStrings = [shell, "-c", cmd]
            let envStrings = envDict.map { "\($0.key)=\($0.value)" }
            var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
            var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
            defer {
                for p in cArgv { free(p) }
                for p in cEnv { free(p) }
            }

            var pid: pid_t = 0
            let spawnSt = posix_spawn(&pid, shell, &actions, &attr, &cArgv, &cEnv)
            // Parent closes child-side FDs immediately
            close(outPipe[1])
            close(errPipe[1])
            if hasStdin { close(inPipe[0]) }

            guard spawnSt == 0 else {
                close(outPipe[0]); close(errPipe[0])
                if hasStdin { close(inPipe[1]) }
                let msg = String(cString: strerror(spawnSt))
                completion(ExecResult(exitCode: -1, stdout: "", stderr: "", timedOut: false, truncated: false,
                                      durationMs: Int(Date().timeIntervalSince(t0) * 1000), spawnError: "posix_spawn: \(msg)"))
                return
            }

            lock.lock(); activePids.insert(pid); lock.unlock()

            // Feed optional stdin on ioQ so writing can't deadlock with reading stdout/stderr.
            if let stdinData, hasStdin {
                let fd = inPipe[1]
                ioQ.async {
                    stdinData.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var off = 0
                        while off < stdinData.count {
                            let n = Darwin.write(fd, base + off, stdinData.count - off)
                            if n > 0 { off += n }
                            else if n < 0 && errno == EINTR { continue }
                            else { break }
                        }
                    }
                    close(fd)
                }
            }

            // Drain stdout & stderr concurrently so the child never blocks on a full 64 KB pipe buffer.
            let ioGroup = DispatchGroup()
            var outData = Data(), errData = Data()
            var outTrunc = false, errTrunc = false

            ioGroup.enter()
            ioQ.async {
                (outData, outTrunc) = self.drainFD(outPipe[0], limit: self.maxOutputBytes)
                ioGroup.leave()
            }
            ioGroup.enter()
            ioQ.async {
                (errData, errTrunc) = self.drainFD(errPipe[0], limit: self.maxOutputBytes)
                ioGroup.leave()
            }

            // Timeout watchdog: SIGTERM entire process group, then SIGKILL 1 s later if still alive.
            var didTimeout = false
            let stateLock = NSLock()
            var finished = false
            let timer = DispatchSource.makeTimerSource(queue: ioQ)
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler {
                stateLock.lock()
                let alreadyDone = finished
                if !alreadyDone { didTimeout = true }
                stateLock.unlock()
                guard !alreadyDone else { return }
                kill(-pid, SIGTERM)
                self.ioQ.asyncAfter(deadline: .now() + 1.0) {
                    stateLock.lock()
                    let done = finished
                    stateLock.unlock()
                    if !done { kill(-pid, SIGKILL) }
                }
            }
            timer.resume()

            var status: Int32 = 0
            while true {
                let r = waitpid(pid, &status, 0)
                if r == -1 && errno == EINTR { continue }
                break
            }

            stateLock.lock()
            finished = true
            let timedOut = didTimeout
            stateLock.unlock()
            timer.cancel()

            // Reap any straggling background children in the process group if timed out.
            if timedOut { kill(-pid, SIGKILL) }

            lock.lock(); activePids.remove(pid); lock.unlock()
            ioGroup.wait()

            let exitCode: Int32
            if (status & 0x7F) == 0 {
                exitCode = (status >> 8) & 0xFF              // WEXITSTATUS
            } else {
                exitCode = -(status & 0x7F)                  // killed by signal (-signum)
            }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            completion(ExecResult(
                exitCode: exitCode,
                stdout: String(decoding: outData, as: UTF8.self),
                stderr: String(decoding: errData, as: UTF8.self),
                timedOut: timedOut,
                truncated: outTrunc || errTrunc,
                durationMs: ms,
                spawnError: nil
            ))
        }
    }

    private func drainFD(_ fd: Int32, limit: Int) -> (Data, Bool) {
        defer { close(fd) }
        var out = Data()
        var truncated = false
        var tmp = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n > 0 {
                if out.count < limit {
                    let take = min(n, limit - out.count)
                    out.append(contentsOf: tmp[0..<take])
                    if take < n { truncated = true }
                } else {
                    truncated = true
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
        return (out, truncated)
    }
}
