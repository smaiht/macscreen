import Foundation
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import CoreVideo
import QuartzCore
import CryptoKit

struct Rect: Equatable {
    var x = 0, y = 0, w = 0, h = 0
}

struct StreamerStatus {
    let width: Int
    let height: Int
    let scale: Double
    let viewerConnected: Bool
    let captureReady: Bool
}

/// Captures the whole display at native pixels, crops the rectangle the viewer asked for (1:1, never scaled),
/// encodes it with the hardware H.264 encoder and sends it over the WebSocket.
/// Flow control by acks: a new frame is encoded only while fewer than `cwnd` frames are unacknowledged.
/// `cwnd` starts at `cfg.inflight` (3), grows while acks come back as fast as the best round trip (a long ping
/// then still gives full fps) and shrinks as soon as they come back slower — a queue is building somewhere.
/// On a slow network the frame rate drops instead of lag piling up.
final class Streamer: NSObject, SCStreamOutput, SCStreamDelegate {
    private let cfg: Config
    private let passwordHash: SHA256.Digest    // compared as hashes: the time it takes says nothing about the password
    private let q: DispatchQueue
    private let input: Input
    private let inputQ = DispatchQueue(label: "macscreen.input")
    private let W: Int, H: Int, scale: Double

    private var stream: SCStream?
    private var last: CVPixelBuffer?
    private var dirty = false

    private var enc: VTCompressionSession?
    private var encW = 0, encH = 0
    private var encoding = false
    private var forceKey = true

    private var viewer: WSConn?
    private var viewerGen: UInt64 = 0
    private var streaming = false
    private var frameWaiters = [(CVPixelBuffer?, Int, Int, Double) -> Void]()
    private var rect: Rect
    private var seq: UInt32 = 0
    private var acked: UInt32 = 0
    private var sentAt = [UInt32: Double]()   // send time of every unacked frame
    private var minRTT = Double.infinity       // best round trip of this viewer: the network without queues
    private var cwnd = 3.0                     // frames allowed in flight
    private var lastCut = 0.0

    private var stFrames = 0, stBytes = 0, stKeys = 0, stEnc = 0.0, stRTT = 0.0, stRTTn = 0
    private var stStart = CACurrentMediaTime()   // since when the counters run
    private var statsTimer: DispatchSourceTimer?

    init(cfg: Config, queue: DispatchQueue, input: Input, width: Int, height: Int, scale: Double) {
        self.cfg = cfg
        self.passwordHash = SHA256.hash(data: Data(cfg.password.utf8))
        self.q = queue
        self.input = input
        self.W = width
        self.H = height
        self.scale = scale
        self.rect = Rect(x: 0, y: 0, w: width, h: height)
        super.init()
    }

    func start() {
        startCapture()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in self?.printStats() }
        t.resume()
        statsTimer = t
    }

    // MARK: capture

    private func startCapture() {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [self] content, error in
            guard let content else {
                log("захват: нет доступа к экрану (\(error?.localizedDescription ?? "?"))")
                exit(1)
            }
            let did = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == did }) ?? content.displays.first else {
                log("захват: дисплей не найден")
                exit(1)
            }
            let c = SCStreamConfiguration()
            c.width = W
            c.height = H
            c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(cfg.fps))
            c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            c.colorSpaceName = CGColorSpace.sRGB
            c.queueDepth = 6
            c.showsCursor = true
            let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: c, delegate: self)
            do {
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
            } catch {
                log("захват: \(error.localizedDescription)")
                exit(1)
            }
            s.startCapture { err in
                if let err {
                    log("захват не стартовал: \(err.localizedDescription)")
                    exit(1)
                }
                log("захват экрана запущен: \(self.W)×\(self.H), до \(self.cfg.fps) к/с")
            }
            q.async { self.stream = s }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = arr.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status == .complete,
              let pb = sb.imageBuffer else { return }
        last = pb
        dirty = true
        if !frameWaiters.isEmpty {
            let waiters = frameWaiters
            frameWaiters.removeAll()
            for cb in waiters { cb(pb, W, H, scale) }
        }
        pump()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("захват остановился: \(error.localizedDescription) — перезапуск через 2 с")
        q.asyncAfter(deadline: .now() + 2) { [weak self] in self?.startCapture() }
    }

    // MARK: viewer

    func attach(_ ws: WSConn) {
        var authed = false
        ws.onText = { [weak self, weak ws] s in
            guard let self, let ws,
                  let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any],
                  let t = o["t"] as? String else { return }
            if !authed {
                guard t == "auth", let k = o["k"] as? String, SHA256.hash(data: Data(k.utf8)) == self.passwordHash else {
                    log("вход: неверный пароль")
                    ws.close(saying: ["t": "err", "m": "bad key"], "неверный пароль")
                    return
                }
                authed = true
                ws.maxMessage = 8 << 20                 // a long paste from the phone
                // the page says why it (re)connects and how old it is: "start, страница 0 с" right after another
                // connection means the page itself was reloaded
                var why = ""
                if let w = o["why"] as? String { why = " (\(w)" + ((o["up"] as? NSNumber).map { ", страница \($0) с" } ?? "") + ")" }
                self.setViewer(ws, why)
                return
            }
            guard ws === self.viewer else { return }
            self.handle(t, o)
        }
        ws.onClose = { [weak self, weak ws] in
            guard let self, let ws, ws === self.viewer else { return }
            self.viewer = nil
            self.viewerGen &+= 1
            self.streaming = false
            let input = self.input
            self.inputQ.async { input.release() }
            log("зритель отключился" + (ws.closeReason.isEmpty ? "" : ": \(ws.closeReason)"))
        }
        ws.start()
        q.asyncAfter(deadline: .now() + 10) { [weak ws] in if !authed { ws?.close("не прислал пароль за 10 с") } }
    }

    private func setViewer(_ ws: WSConn, _ why: String) {
        let old = viewer
        viewer = ws
        viewerGen &+= 1
        streaming = false
        acked = seq
        sentAt.removeAll()
        minRTT = .infinity
        cwnd = Double(cfg.inflight)
        resetStats()
        forceKey = true
        let input = self.input
        inputQ.async { input.release() }
        if let old, old !== ws {
            old.close(saying: ["t": "err", "m": "replaced"], "заменён новым подключением")
            log("прежний зритель заменён")
        }
        ws.sendJSON(["t": "hello", "w": W, "h": H, "scale": scale])
        log("зритель подключился\(why)")
    }

    private func handle(_ t: String, _ o: [String: Any]) {
        switch t {
        case "rect":
            guard let r = parseRect(o) else { return }
            if r != rect || !streaming {
                if r.w != rect.w || r.h != rect.h { forceKey = true }
                rect = r
                dirty = true
            }
            if !streaming {
                streaming = true
                forceKey = true
                dirty = true
            }
            pump()
        case "ack":
            if let s = (o["s"] as? NSNumber)?.uint32Value, Int32(bitPattern: s &- acked) > 0,
               Int32(bitPattern: seq &- s) >= 0 {
                if let t = sentAt[s] {
                    let now = CACurrentMediaTime(), rtt = now - t
                    minRTT = min(minRTT, rtt)
                    stRTT += rtt
                    stRTTn += 1
                    // a long path also jitters more (VPN to the VPS: ±100 ms at 500 ms), so the margins scale with it
                    let queued = rtt - minRTT
                    if queued > max(0.15, minRTT * 0.5) {
                        // came back late: something on the way is queueing — back off, once per round trip
                        if now - lastCut > minRTT {
                            cwnd = max(Double(cfg.inflight), cwnd * 0.6)
                            lastCut = now
                        }
                    } else if queued < max(0.05, minRTT * 0.25), Int(seq &- acked) + 1 >= Int(cwnd) {
                        // on time and the window was in use: one more (doubles every round trip)
                        cwnd = min(Double(maxInflight), cwnd + 1)
                    }
                }
                var k = acked &+ 1
                while Int32(bitPattern: s &- k) >= 0 { sentAt.removeValue(forKey: k); k = k &+ 1 }
                acked = s
            }
            pump()
        case "kf":
            forceKey = true
            dirty = true
            pump()
        case "ping":
            let (x, y) = input.pointer()
            viewer?.sendJSON(["t": "pong", "c": o["c"] ?? 0, "x": x, "y": y])
        case "clip_get":
            let target = viewer
            let input = self.input
            inputQ.async { [weak self] in
                let text = input.readClipboard()
                self?.q.async {
                    guard let self, let target, target === self.viewer else { return }
                    target.sendJSON(["t": "clip", "s": text])
                    log("ввод: буфер мака → телефон (\(text.count) симв.)")
                }
            }
        default:
            let input = self.input
            inputQ.async { input.handle(t, o) }
        }
    }

    // MARK: HTTP API helpers

    func statusSnapshot(_ completion: @escaping (StreamerStatus) -> Void) {
        q.async { [self] in
            completion(StreamerStatus(width: W, height: H, scale: scale, viewerConnected: viewer != nil, captureReady: last != nil))
        }
    }

    func latestFrame(waitMs: Int, completion: @escaping (CVPixelBuffer?, Int, Int, Double) -> Void) {
        q.async { [self] in
            if let pb = last {
                completion(pb, W, H, scale)
                return
            }
            var called = false
            let once: (CVPixelBuffer?, Int, Int, Double) -> Void = { pb, w, h, s in
                guard !called else { return }
                called = true
                completion(pb, w, h, s)
            }
            frameWaiters.append(once)
            q.asyncAfter(deadline: .now() + .milliseconds(waitMs)) { [weak self] in
                guard let self, !called else { return }
                once(self.last, self.W, self.H, self.scale)
            }
        }
    }

    func dispatchInputSteps(_ steps: [[String: Any]], completion: @escaping (Int) -> Void) {
        let input = self.input
        inputQ.async {
            var count = 0
            for step in steps {
                guard let t = step["t"] as? String else { continue }
                if t == "wait" {
                    let ms = max(0, min(5000, (step["ms"] as? NSNumber)?.intValue ?? 0))
                    if ms > 0 { usleep(useconds_t(ms) * 1000) }
                } else {
                    input.handle(t, step)
                }
                count += 1
            }
            completion(count)
        }
    }

    func releaseInputSync() {
        let sem = DispatchSemaphore(value: 0)
        let input = self.input
        inputQ.async {
            input.release()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 0.5)
    }

    private func parseRect(_ o: [String: Any]) -> Rect? {
        func n(_ k: String) -> Int? { (o[k] as? NSNumber)?.intValue }
        guard var x = n("x"), var y = n("y"), var w = n("w"), var h = n("h") else { return nil }
        x = max(0, min(x, W - 64)) & ~1
        y = max(0, min(y, H - 64)) & ~1
        w = max(64, min(w, W - x)) & ~1
        h = max(64, min(h, H - y)) & ~1
        return Rect(x: x, y: y, w: w, h: h)
    }

    // MARK: encode + send

    private func pump() {
        guard let v = viewer, !v.closed, streaming, !encoding, dirty, let pb = last else { return }
        guard canSend() else { return }
        dirty = false
        encode(pb)
    }

    /// More frames in flight than one round trip at full fps would not help (≥ cfg.inflight, ≤ 24).
    private var maxInflight: Int {
        guard minRTT.isFinite else { return cfg.inflight }
        return min(24, max(cfg.inflight, Int((Double(cfg.fps) * minRTT).rounded(.up)) + 2))
    }

    private func canSend() -> Bool { Int(seq &- acked) < Int(cwnd) }

    private func encode(_ src: CVPixelBuffer) {
        let r = rect
        if enc == nil || encW != r.w || encH != r.h {
            makeEncoder(r.w, r.h)
            forceKey = true
        }
        guard let enc else { return }
        let frame: CVPixelBuffer
        if r.x == 0, r.y == 0, r.w == CVPixelBufferGetWidth(src), r.h == CVPixelBufferGetHeight(src) {
            frame = src
        } else if let pool = VTCompressionSessionGetPixelBufferPool(enc), let f = crop(src, r, pool) {
            frame = f
        } else {
            log("не смог вырезать кусок \(r)")
            return
        }
        let key = forceKey
        let gen = viewerGen
        forceKey = false
        encoding = true
        let t0 = CACurrentMediaTime()
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        let st = VTCompressionSessionEncodeFrame(enc, imageBuffer: frame,
                                                 presentationTimeStamp: CMTime(seconds: t0, preferredTimescale: 1_000_000),
                                                 duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, flags, sb in
            let pkt = Packet.make(status, flags, sb)
            let dt = CACurrentMediaTime() - t0
            self?.q.async { self?.encoded(pkt, r, key, gen, dt) }
        }
        if st != noErr {
            log("кодек: ошибка \(st), пересоздаю")
            encoding = false
            VTCompressionSessionInvalidate(enc)
            self.enc = nil
            forceKey = true
            dirty = true
            q.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.pump() }
        }
    }

    private func encoded(_ p: Packet?, _ r: Rect, _ wantedKey: Bool, _ gen: UInt64, _ dt: Double) {
        encoding = false
        // Viewer changed or disconnected while this frame was mid-encode: never deliver a stale P-frame to the new viewer.
        guard gen == viewerGen else {
            if viewer != nil && streaming {
                dirty = true
                pump()
            }
            return
        }
        guard let p else {
            log("кодек: ошибка кадра, пересоздаю")
            if let e = enc { VTCompressionSessionInvalidate(e) }
            enc = nil
            forceKey = true
            dirty = true
            q.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.pump() }
            return
        }
        if p.data.isEmpty {                         // encoder dropped the frame
            if wantedKey { forceKey = true }
            dirty = true
            pump()
            return
        }
        guard let v = viewer, streaming else { return }
        seq &+= 1
        let cl = p.key ? (p.avcC?.count ?? 0) : 0
        var m = Data(capacity: 16 + cl + p.data.count)
        m.append(1)
        m.append(p.key ? 1 : 0)
        for x in [r.x, r.y, r.w, r.h] { m.append(UInt8(x & 0xFF)); m.append(UInt8((x >> 8) & 0xFF)) }
        for k in 0..<4 { m.append(UInt8((seq >> (8 * UInt32(k))) & 0xFF)) }
        m.append(UInt8(cl & 0xFF))
        m.append(UInt8(cl >> 8))
        if cl > 0, let a = p.avcC { m.append(a) }
        m.append(p.data)
        v.send(m)
        sentAt[seq] = CACurrentMediaTime()
        stFrames += 1
        stBytes += m.count
        stEnc += dt
        if p.key { stKeys += 1 }
        pump()
    }

    private func makeEncoder(_ w: Int, _ h: Int) {
        if let e = enc { VTCompressionSessionInvalidate(e) }
        enc = nil
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue!] as CFDictionary
        let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                     kCVPixelBufferWidthKey: w,
                     kCVPixelBufferHeightKey: h,
                     kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as [CFString: Any] as CFDictionary
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_H264,
                                            encoderSpecification: spec, imageBufferAttributes: attrs,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                            compressionSessionOut: &s)
        guard st == noErr, let s else {
            log("кодек: не создался (\(st)) для \(w)×\(h)")
            return
        }
        func set(_ k: CFString, _ v: CFTypeRef) {
            let r = VTSessionSetProperty(s, key: k, value: v)
            if r != noErr { log("кодек: свойство \(k) не принято (\(r))") }
        }
        // measured on M4: RealTime=false + speed priority = same size, no 25–30 ms latency spikes (p90 17 ms vs 28 ms)
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 1_000_000 as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 1_000_000 as CFNumber)
        set(kVTCompressionPropertyKey_Quality, cfg.quality as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, cfg.fps as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(s)
        enc = s
        encW = w
        encH = h
    }

    /// Copy the rectangle out of the full-screen NV12 frame, pixel for pixel.
    private func crop(_ src: CVPixelBuffer, _ r: Rect, _ pool: CVPixelBufferPool) -> CVPixelBuffer? {
        guard CVPixelBufferGetPlaneCount(src) == 2 else { return nil }
        let sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src)
        guard r.x >= 0, r.y >= 0, r.w > 0, r.h > 0, r.x + r.w <= sw, r.y + r.h <= sh else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let dst = out else { return nil }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        for plane in 0..<2 {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                  let d = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { return nil }
            let ss = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
            let ds = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
            let rows = plane == 0 ? r.h : r.h / 2
            let y0 = plane == 0 ? r.y : r.y / 2
            for row in 0..<rows {
                memcpy(d + row * ds, s + (y0 + row) * ss + r.x, r.w)
            }
        }
        CVBufferPropagateAttachments(src, dst)
        return dst
    }

    /// Every 5 s: what went out since the previous line (or since this viewer connected), over the real time.
    /// The counters are cleared even when nothing is printed: a gone viewer's frames used to leak into the
    /// next viewer's line and gave e.g. "51 к/с" at a 30 fps cap.
    private func printStats() {
        let dt = CACurrentMediaTime() - stStart
        guard dt >= 1 else { return }               // the viewer connected just now: count it into the next line
        defer { resetStats() }
        guard viewer != nil, stFrames > 0 else { return }
        log(String(format: "→ %.1f к/с, %.0f кбит/с, кадр %.1f КБ (ключевых %d), кодек %.1f мс, кусок %d×%d, в пути %d из %d, пинг кадров %.0f мс (лучший %.0f)",
                   Double(stFrames) / dt, Double(stBytes) * 8 / dt / 1000, Double(stBytes) / Double(stFrames) / 1024,
                   stKeys, stEnc / Double(stFrames) * 1000, rect.w, rect.h, Int(seq &- acked), Int(cwnd),
                   stRTTn > 0 ? stRTT / Double(stRTTn) * 1000 : 0, minRTT.isFinite ? minRTT * 1000 : 0))
    }

    private func resetStats() {
        stFrames = 0; stBytes = 0; stKeys = 0; stEnc = 0; stRTT = 0; stRTTn = 0
        stStart = CACurrentMediaTime()
    }
}

private struct Packet {
    var key: Bool
    var avcC: Data?
    var data: Data

    static func make(_ status: OSStatus, _ flags: VTEncodeInfoFlags, _ sb: CMSampleBuffer?) -> Packet? {
        guard status == noErr else { return nil }
        if flags.contains(.frameDropped) { return Packet(key: false, avcC: nil, data: Data()) }
        guard let sb, let bb = CMSampleBufferGetDataBuffer(sb) else { return Packet(key: false, avcC: nil, data: Data()) }
        var key = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = arr.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            key = !notSync
        }
        var avcC: Data?
        if key, let fd = CMSampleBufferGetFormatDescription(sb),
           let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] {
            avcC = atoms["avcC"] as? Data
        }
        let n = CMBlockBufferGetDataLength(bb)
        var d = Data(count: n)
        let st = d.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: n, destination: raw.baseAddress!)
        }
        guard st == kCMBlockBufferNoErr else { return nil }
        return Packet(key: key, avcC: avcC, data: d)
    }
}
