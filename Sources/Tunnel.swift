import Foundation

/// Keeps `ssh -R` to the VPS alive: VPS 127.0.0.1:remotePort → this Mac 127.0.0.1:localPort.
/// nginx on the VPS proxies the public page to that port.
final class Tunnel {
    private let remote: String
    private let sshPort: String
    private let localPort: UInt16
    private let remotePort: UInt16
    private let publicURL: String
    private let q = DispatchQueue(label: "macscreen.tunnel")
    private let lock = NSLock()
    private var activeProc: Process?
    private var stdinPipe: Pipe?
    private var backoff = 2.0
    private var stopping = false

    init(remote: String, sshPort: String, localPort: UInt16, remotePort: UInt16, publicURL: String) {
        self.remote = remote
        self.sshPort = sshPort
        self.localPort = localPort
        self.remotePort = remotePort
        self.publicURL = publicURL
    }

    func start() { q.async { self.connect() } }

    func stop() {
        lock.lock()
        stopping = true
        let p = activeProc
        lock.unlock()
        p?.terminate()
    }

    private func isStopping() -> Bool {
        lock.lock()
        let s = stopping
        lock.unlock()
        return s
    }

    private func setActiveProc(_ p: Process?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopping {
            activeProc = nil
            return false
        }
        activeProc = p
        return true
    }

    private func connect() {
        guard !isStopping() else { return }
        freeRemotePort()
        guard !isStopping() else { return }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // -tt + a remote `sleep` makes both ends treat the session as interactive → TCP_NODELAY (no Nagle delays).
        p.arguments = ["-tt", "-e", "none", "-p", sshPort,
                       "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                       "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
                       "-o", "ExitOnForwardFailure=yes", "-o", "StrictHostKeyChecking=accept-new",
                       "-R", "127.0.0.1:\(remotePort):127.0.0.1:\(localPort)",
                       remote, "exec sleep infinity"]
        let inPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            guard let s = String(data: d, encoding: .utf8) else { return }
            for line in s.split(whereSeparator: \.isNewline) where !line.isEmpty { log("ssh: \(line)") }
        }
        let started = Date()
        p.terminationHandler = { [weak self] pr in
            errPipe.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            self.q.async {
                guard !self.isStopping() else { return }
                let up = Date().timeIntervalSince(started)
                self.backoff = up > 30 ? 2 : min(self.backoff * 2, 30)
                log("туннель отвалился (код \(pr.terminationStatus)), повтор через \(Int(self.backoff)) с")
                self.q.asyncAfter(deadline: .now() + self.backoff) { self.connect() }
            }
        }
        guard setActiveProc(p) else { return }
        do {
            try p.run()
        } catch {
            _ = setActiveProc(nil)
            log("туннель: не смог запустить ssh: \(error)")
            q.asyncAfter(deadline: .now() + 10) { self.connect() }
            return
        }
        stdinPipe = inPipe
        log("туннель: подключаюсь к \(remote)…")
        q.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillSame = (self.activeProc === p) && !self.stopping
            self.lock.unlock()
            guard stillSame, p.isRunning else { return }
            log("туннель поднят → \(self.publicURL)")
        }
    }

    /// If the previous connection died without the server noticing, its sshd still holds the port
    /// and a new -R would be refused. Kill only an sshd listening on that port.
    private func freeRemotePort() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let cmd = #"pid=$(ss -ltnpH 'sport = :\#(remotePort)' | grep -oE '"sshd(-session)?",pid=[0-9]+' | head -1 | grep -oE '[0-9]+$'); [ -n "$pid" ] && kill $pid; true"#
        p.arguments = ["-p", sshPort, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new", remote, cmd]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard setActiveProc(p) else { return }
        do {
            try p.run()
            p.waitUntilExit()
        } catch {}
        _ = setActiveProc(nil)
    }
}
