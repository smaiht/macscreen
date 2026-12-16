import Foundation
import AppKit
import CoreImage
import IOKit.pwr_mgt
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)

private let tsFormat: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm:ss"
    return f
}()

/// Everything printed by log() also goes to ~/Library/Logs/macscreen.log (rotated at 5 MB), so it can be
/// read without the Terminal window: `tail -f ~/Library/Logs/macscreen.log`.
let logPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/macscreen.log").path
private let logFile: UnsafeMutablePointer<FILE>? = {
    if let size = (try? FileManager.default.attributesOfItem(atPath: logPath))?[.size] as? Int, size > 5 << 20 {
        try? FileManager.default.removeItem(atPath: logPath + ".1")
        try? FileManager.default.moveItem(atPath: logPath, toPath: logPath + ".1")
    }
    return fopen(logPath, "a")
}()

private let logLock = NSLock()

func log(_ s: String) {
    logLock.lock()
    defer { logLock.unlock() }
    let line = "\(tsFormat.string(from: Date())) \(s)\n"
    fputs(line, stdout)
    if let f = logFile { fputs(line, f); fflush(f) }
}

/// The folder with the binary: web/ and .env are looked up next to it.
let appDir = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
    .resolvingSymlinksInPath().deletingLastPathComponent()

/// KEY=value lines from .env (see .env.example). Not a shell file: nothing is expanded, quotes around a value are dropped.
func loadEnv(_ url: URL) -> [String: String] {
    guard let s = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
    var env: [String: String] = [:]
    for raw in s.split(whereSeparator: \.isNewline) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
        var v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if v.count >= 2, let q = v.first, q == "\"" || q == "'", v.last == q { v = String(v.dropFirst().dropLast()) }
        env[line[..<eq].trimmingCharacters(in: .whitespaces)] = v
    }
    return env
}
let envPath = appDir.appendingPathComponent(".env")
let env = loadEnv(envPath)
let domain = env["DOMAIN", default: ""], sshHost = env["SSH_HOST", default: ""], sshUser = env["SSH_USER", default: ""]

struct Config {
    var port: UInt16 = UInt16(env["PORT", default: ""]) ?? 8787
    var tunnel = true
    var remote = sshUser.isEmpty ? sshHost : "\(sshUser)@\(sshHost)"
    var sshPort = env["SSH_PORT", default: ""].isEmpty ? "22" : env["SSH_PORT"]!
    var remotePort: UInt16 = UInt16(env["PORT", default: ""]) ?? 8787
    var publicURL = domain.isEmpty ? "" : "https://\(domain)/"
    var password = env["PASSWORD", default: ""]
    var fps = 30
    var quality = 0.65
    var inflight = 3
    var awake = true
    var webDir = appDir.appendingPathComponent("web")
}

let usage = """
macscreen — экран мака в браузер (телефон) через свой VPS
Настройки (домен, VPS, порт, пароль) — в .env рядом с программой, образец: .env.example

  macscreen               запустить (захват + веб-сервер + ssh-туннель)
  macscreen qr            показать ссылку с паролем и QR-код для телефона
  macscreen url           только ссылку с паролем

  --local                 без туннеля, только http://localhost:PORT
  --port N                локальный порт (PORT из .env, иначе 8787)
  --fps N                 максимум кадров/с (30)
  --quality Q             качество 0..1 (0.65)
  --inflight N            сколько кадров всегда можно слать без подтверждения (3);
                          при большом пинге лимит растёт сам, пока сеть успевает
  --no-awake              не мешать маку засыпать/блокироваться
"""

var cfg = Config()
var mode = "run"
var argv = Array(CommandLine.arguments.dropFirst())
func nextArg() -> String {
    guard !argv.isEmpty else { print(usage); exit(2) }
    return argv.removeFirst()
}
while !argv.isEmpty {
    let a = argv.removeFirst()
    switch a {
    case "qr", "url": mode = a
    case "--local", "--no-tunnel": cfg.tunnel = false
    case "--no-awake": cfg.awake = false
    case "--port": cfg.port = UInt16(nextArg()) ?? cfg.port
    case "--fps": cfg.fps = max(1, min(60, Int(nextArg()) ?? cfg.fps))
    case "--quality": cfg.quality = max(0.1, min(1, Double(nextArg()) ?? cfg.quality))
    case "--inflight": cfg.inflight = max(1, Int(nextArg()) ?? cfg.inflight)
    case "-h", "--help": print(usage); exit(0)
    default: print("непонятный аргумент: \(a)\n"); print(usage); exit(2)
    }
}

// MARK: - settings check

var missing: [String] = []
if cfg.password.isEmpty { missing.append("PASSWORD") }
if cfg.tunnel || mode != "run" {
    if domain.isEmpty { missing.append("DOMAIN") }
    if cfg.tunnel && mode == "run" && sshHost.isEmpty { missing.append("SSH_HOST") }
}
if !missing.isEmpty {
    print("В \(envPath.path) не заданы: \(missing.joined(separator: ", ")).")
    print("Скопируй .env.example в .env и заполни (пароль можно сделать так: openssl rand -hex 16).")
    exit(1)
}

func printQR(_ text: String) {
    guard let f = CIFilter(name: "CIQRCodeGenerator") else { return }
    f.setValue(Data(text.utf8), forKey: "inputMessage")
    f.setValue("L", forKey: "inputCorrectionLevel")
    guard let img = f.outputImage, let cg = CIContext().createCGImage(img, from: img.extent) else { return }
    let w = cg.width, h = cg.height
    var px = [UInt8](repeating: 255, count: w * h)
    px.withUnsafeMutableBytes { raw in
        let c = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        c?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    func dark(_ x: Int, _ y: Int) -> Bool { x >= 0 && y >= 0 && x < w && y < h && px[y * w + x] < 128 }
    let quiet = 2
    var out = ""
    var y = -quiet
    while y < h + quiet {
        for x in -quiet..<(w + quiet) {
            let fg = dark(x, y) ? 16 : 231, bg = dark(x, y + 1) ? 16 : 231
            out += "\u{1B}[38;5;\(fg)m\u{1B}[48;5;\(bg)m▀"
        }
        out += "\u{1B}[0m\n"
        y += 2
    }
    print(out, terminator: "")
}

// the page decodes it (decodeURIComponent), so any characters in the password survive the URL and the QR
let urlSafe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
let link = cfg.publicURL + "#k=" + (cfg.password.addingPercentEncoding(withAllowedCharacters: urlSafe) ?? cfg.password)

if mode == "url" { print(link); exit(0) }
if mode == "qr" {
    print("Открой на телефоне (наведи камеру):\n")
    printQR(link)
    print("\n\(link)\n")
    exit(0)
}

// MARK: - run

if !CGPreflightScreenCaptureAccess() {
    _ = CGRequestScreenCaptureAccess()
    log("Нет доступа к записи экрана. Системные настройки → Конфиденциальность → Запись экрана → включи свой терминал, перезапусти его и macscreen.")
    exit(1)
}
if !AXIsProcessTrusted() {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(opts)
    log("ВНИМАНИЕ: нет доступа «Универсальный доступ» — смотреть можно, управлять нельзя. Включи терминал в Конфиденциальность → Универсальный доступ.")
}

let displayID = CGMainDisplayID()
guard let dmode = CGDisplayCopyDisplayMode(displayID) else { log("нет дисплея"); exit(1) }
let screenW = dmode.pixelWidth, screenH = dmode.pixelHeight
let screenScale = Double(dmode.pixelWidth) / Double(max(1, dmode.width))

var awakeAssertion: IOPMAssertionID = 0
var userActivityID: IOPMAssertionID = 0
var awakeTimer: DispatchSourceTimer?
let awakeLock = NSLock()
if cfg.awake {
    IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                "macscreen: удалённый экран" as CFString, &awakeAssertion)
    let t = DispatchSource.makeTimerSource(queue: .global())
    t.schedule(deadline: .now(), repeating: 30)
    t.setEventHandler {
        awakeLock.lock()
        // Reusing the same assertion ID updates the existing assertion instead of leaking a new one every 30 s.
        IOPMAssertionDeclareUserActivity("macscreen" as CFString, kIOPMUserActiveLocal, &userActivityID)
        awakeLock.unlock()
    }
    t.resume()
    awakeTimer = t
}

let q = DispatchQueue(label: "macscreen.main")
let input = Input(scale: screenScale)
let streamer = Streamer(cfg: cfg, queue: q, input: input, width: screenW, height: screenH, scale: screenScale)
let execRunner = ExecRunner()
let api = API(password: cfg.password, streamer: streamer, input: input, execRunner: execRunner)
let tunnel: Tunnel? = cfg.tunnel ? Tunnel(remote: cfg.remote, sshPort: cfg.sshPort, localPort: cfg.port, remotePort: cfg.remotePort, publicURL: cfg.publicURL) : nil
let server = HTTPServer(port: cfg.port, webDir: cfg.webDir, queue: q)
server.onWebSocket = { ws in streamer.attach(ws) }
server.onAPI = { req, reply in api.handle(req, reply: reply) }
server.onReady = {
    streamer.start()
    tunnel?.start()
}
do { try server.start() } catch { log("не смог занять порт \(cfg.port): \(error)"); exit(1) }

if !FileManager.default.fileExists(atPath: cfg.webDir.appendingPathComponent("index.html").path) {
    log("ВНИМАНИЕ: нет \(cfg.webDir.path)/index.html")
}

let day = DateFormatter()
day.dateFormat = "yyyy-MM-dd"
log("старт \(day.string(from: Date())), экран \(screenW)×\(screenH) (×\(screenScale)), локально: http://localhost:\(cfg.port)/#k=…, лог: \(logPath)")
if cfg.tunnel { log("снаружи: \(cfg.publicURL)   ссылка с паролем и QR: macscreen qr") }
if cfg.awake { log("мак не будет засыпать и блокироваться, пока программа запущена (--no-awake чтобы отключить)") }

var signalSources: [DispatchSourceSignal] = []
for s in [SIGINT, SIGTERM, SIGHUP] {
    signal(s, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
    src.setEventHandler {
        awakeTimer?.cancel()
        awakeLock.lock()
        if awakeAssertion != 0 { IOPMAssertionRelease(awakeAssertion); awakeAssertion = 0 }
        if userActivityID != 0 { IOPMAssertionRelease(userActivityID); userActivityID = 0 }
        awakeLock.unlock()
        tunnel?.stop()
        execRunner.stopAll()
        streamer.releaseInputSync()
        log("выход")
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

RunLoop.main.run()
