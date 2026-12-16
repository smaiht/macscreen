import Foundation
import CoreGraphics
import AppKit

/// Turns viewer messages into real mouse/keyboard events. Coordinates arrive in screen pixels
/// (the same space as the video), CGEvent wants points.
final class Input {
    private let scale: Double
    private let src = CGEventSource(stateID: .hidSystemState)
    private var leftDown = false
    private var dragFlags: CGEventFlags = []
    private var dragMoves = 0
    private var last: CGPoint                 // where we last put the pointer (for event deltas)

    init(scale: Double) {
        self.scale = scale
        last = CGEvent(source: nil)?.location ?? .zero
    }

    func handle(_ t: String, _ o: [String: Any]) {
        switch t {
        case "move":
            guard let p = point(o) else { return }
            if leftDown {
                dragMoves += 1
                mouse(.leftMouseDragged, p, .left, 1, dragFlags)
            } else {
                mouse(.mouseMoved, p, .left)
            }
        case "click":
            guard let p = point(o) else { return }
            release()
            let right = (o["b"] as? NSNumber)?.intValue == 1
            let n = Int64(max(1, min(3, (o["n"] as? NSNumber)?.intValue ?? 1)))
            let f = flags(o)
            mouse(.mouseMoved, p, .left)
            if right {
                mouse(.rightMouseDown, p, .right, n, f)
                mouse(.rightMouseUp, p, .right, n, f)
            } else {
                mouse(.leftMouseDown, p, .left, n, f)
                mouse(.leftMouseUp, p, .left, n, f)
            }
            log("ввод: \(right ? "правый клик" : n > 1 ? "клик ×\(n)" : "клик") \(str(p))\(str(f))")
        case "down":                                    // drag starts: left button goes down and stays down
            guard let p = point(o) else { return }
            release()
            dragFlags = flags(o)
            dragMoves = 0
            mouse(.mouseMoved, p, .left)
            mouse(.leftMouseDown, p, .left, 1, dragFlags)
            leftDown = true
            log("ввод: тащу от \(str(p))\(str(dragFlags))")
        case "up":
            guard let p = point(o) else { return }
            mouse(.leftMouseUp, p, .left, 1, dragFlags)
            if leftDown { log("ввод: отпустил \(str(p)), сдвигов \(dragMoves)") }
            leftDown = false
            dragFlags = []
        case "scroll":
            guard let p = point(o) else { return }
            mouse(.mouseMoved, p, .left)
            let dy = Int32(((num(o["dy"]) ?? 0) / scale).rounded())
            let dx = Int32(((num(o["dx"]) ?? 0) / scale).rounded())
            if dx != 0 || dy != 0,
               let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                // without this the event takes the cursor position from before the move above,
                // and the first scroll of a gesture lands in whatever window the cursor was over
                e.location = p
                e.flags = []
                e.post(tap: .cghidEventTap)
            }
        case "key":
            guard let k = o["k"] as? String, !k.isEmpty else { return }
            let f = flags(o)
            key(k, f)
            // live typing sends every letter and ⌫ as its own message: keep those out of the log
            let plain = f.subtracting(.maskShift).isEmpty
            if !(plain && (k.count == 1 || k == "Backspace")) { log("ввод: клавиша \(k)\(str(f))") }
        case "text":
            guard let s = o["s"] as? String, !s.isEmpty else { return }
            let enter = (o["enter"] as? Bool) == true
            if s.count <= 32 && !s.contains(where: \.isNewline) {
                // short text (a letter, a picked suggestion, a word): typed, the clipboard stays untouched
                for ch in s {
                    key(String(ch), [])
                    usleep(1_000)
                }
            } else {
                paste(s)                               // long or multi-line: one paste (terminals get it as a block)
            }
            if enter {
                usleep(80_000)
                key("Enter", [])
            }
            if s.count > 1 || enter { log("ввод: текст \(s.count) симв.\(enter ? " + Enter" : "")") }
        default:
            break
        }
    }

    /// Lets go of the left button if a drag is still holding it (viewer gone, a click arrived instead of "up"…):
    /// otherwise the Mac keeps a stuck button and every real mouse move becomes a drag.
    /// Where the pointer is now, in screen pixels (the phone's touchpad cursor syncs to it).
    func pointer() -> (Int, Int) {
        let p = CGEvent(source: nil)?.location ?? .zero      // not `last`: that one belongs to the input queue
        return (Int((p.x * scale).rounded()), Int((p.y * scale).rounded()))
    }

    func release() {
        guard leftDown else { return }
        mouse(.leftMouseUp, last, .left, 1, dragFlags)
        leftDown = false
        dragFlags = []
        log("ввод: отпустил кнопку (перетаскивание не закончилось)")
    }

    func readClipboard() -> String {
        if Thread.isMainThread {
            return NSPasteboard.general.string(forType: .string) ?? ""
        }
        return DispatchQueue.main.sync {
            NSPasteboard.general.string(forType: .string) ?? ""
        }
    }

    func writeClipboard(_ s: String) {
        let work = {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(s, forType: .string)
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.sync(execute: work) }
    }

    // MARK: mouse

    /// A number from the phone, kept within ±100 000: converting a huge or infinite value to an integer
    /// (event deltas, scroll) would crash the program.
    private func num(_ v: Any?) -> Double? {
        guard let d = (v as? NSNumber)?.doubleValue, d.isFinite else { return nil }
        return max(-100_000, min(100_000, d))
    }

    private func point(_ o: [String: Any]) -> CGPoint? {
        guard let x = num(o["x"]), let y = num(o["y"]) else { return nil }
        return CGPoint(x: x / scale, y: y / scale)
    }

    private func str(_ p: CGPoint) -> String { "(\(Int(p.x)), \(Int(p.y)) pt)" }

    private func str(_ f: CGEventFlags) -> String {
        var s = ""
        if f.contains(.maskControl) { s += "⌃" }
        if f.contains(.maskAlternate) { s += "⌥" }
        if f.contains(.maskShift) { s += "⇧" }
        if f.contains(.maskCommand) { s += "⌘" }
        return s.isEmpty ? "" : " " + s
    }

    private func flags(_ o: [String: Any]) -> CGEventFlags {
        var f: CGEventFlags = []
        for m in (o["m"] as? [String]) ?? [] {
            switch m {
            case "ctrl": f.insert(.maskControl)
            case "alt": f.insert(.maskAlternate)
            case "shift": f.insert(.maskShift)
            case "cmd": f.insert(.maskCommand)
            default: break
            }
        }
        return f
    }

    private func mouse(_ type: CGEventType, _ p: CGPoint, _ b: CGMouseButton, _ clicks: Int64 = 1, _ f: CGEventFlags = []) {
        guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: b) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clicks)
        if type == .mouseMoved || type == .leftMouseDragged {
            // real mice report how far they moved; some apps (canvases, 3D views) read only that
            e.setIntegerValueField(.mouseEventDeltaX, value: Int64((p.x - last.x).rounded()))
            e.setIntegerValueField(.mouseEventDeltaY, value: Int64((p.y - last.y).rounded()))
        }
        e.flags = f        // always: otherwise the event inherits leftovers (e.g. Fn after an arrow key)
        e.post(tap: .cghidEventTap)
        last = p
    }

    // MARK: keyboard

    private static let codes: [String: CGKeyCode] = [
        "Enter": 0x24, "Tab": 0x30, "Space": 0x31, " ": 0x31, "Backspace": 0x33, "Escape": 0x35, "Delete": 0x75,
        "Home": 0x73, "End": 0x77, "PageUp": 0x74, "PageDown": 0x79,
        "ArrowLeft": 0x7B, "ArrowRight": 0x7C, "ArrowDown": 0x7D, "ArrowUp": 0x7E,
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09,
        "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14,
        "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E,
        "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
    ]
    /// ЙЦУКЕН → the same physical key on QWERTY, so ⌃ + «с» from a Russian phone keyboard is still ⌃C.
    private static let ru: [Character: String] = [
        "й": "q", "ц": "w", "у": "e", "к": "r", "е": "t", "н": "y", "г": "u", "ш": "i", "щ": "o", "з": "p", "х": "[", "ъ": "]",
        "ф": "a", "ы": "s", "в": "d", "а": "f", "п": "g", "р": "h", "о": "j", "л": "k", "д": "l", "ж": ";", "э": "'",
        "я": "z", "ч": "x", "с": "c", "м": "v", "и": "b", "т": "n", "ь": "m", "б": ",", "ю": ".",
    ]
    private static let navKeys: Set<CGKeyCode> = [0x73, 0x77, 0x74, 0x79, 0x75, 0x7B, 0x7C, 0x7D, 0x7E]
    private static let modifiers: [(CGEventFlags, CGKeyCode)] = [
        (.maskControl, 0x3B), (.maskAlternate, 0x3A), (.maskShift, 0x38), (.maskCommand, 0x37),
    ]

    private func key(_ name: String, _ f0: CGEventFlags) {
        var f = f0
        var lookup = name
        if name.count == 1 {
            if name == "\n" || name == "\r" { return key("Enter", f0) }
            // A plain character is typed as itself: a key code would give a different letter
            // when the Mac has another layout on (with Russian on, the "a" key types «ф»).
            if f0.subtracting(.maskShift).isEmpty, name != " " {
                typeUnicode(f0.contains(.maskShift) ? name.uppercased() : name)
                return
            }
            lookup = name.lowercased()
            if name != lookup { f.insert(.maskShift) }          // "R" → shift+r
            if let c = lookup.first, let latin = Self.ru[c] { lookup = latin }
        }
        guard let code = Self.codes[lookup] else {
            if f0.isEmpty { typeUnicode(name) }                  // any other single char (ru, symbols)
            return
        }
        var held: CGEventFlags = []
        for (flag, mcode) in Self.modifiers where f.contains(flag) {
            held.insert(flag)
            keyEvent(mcode, true, held)
        }
        var kf = held
        if Self.navKeys.contains(code) {
            kf.insert(.maskSecondaryFn)
            if code >= 0x7B { kf.insert(.maskNumericPad) }
        }
        keyEvent(code, true, kf)
        keyEvent(code, false, kf)
        for (flag, mcode) in Self.modifiers.reversed() where f.contains(flag) {
            held.remove(flag)
            keyEvent(mcode, false, held)
        }
    }

    private func keyEvent(_ code: CGKeyCode, _ down: Bool, _ f: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { return }
        e.flags = f
        e.post(tap: .cghidEventTap)
    }

    private func typeUnicode(_ s: String) {
        let all = Array(s.utf16)
        guard !all.isEmpty else { return }
        // CGEventKeyboardSetUnicodeString caps at 20 UTF-16 code units per event; always clear leftover flags.
        var offset = 0
        while offset < all.count {
            let end = min(offset + 20, all.count)
            let chunk = Array(all[offset..<end])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                e.flags = []
                chunk.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                e.post(tap: .cghidEventTap)
            }
            offset = end
        }
    }

    /// Longer text goes through the clipboard (⌘V): works the same in terminals, editors and browsers.
    /// The previous clipboard contents are put back afterwards.
    private func paste(_ s: String) {
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = DispatchQueue.main.sync {
            let pb = NSPasteboard.general
            let items = (pb.pasteboardItems ?? []).map { item in
                item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
            }
            pb.clearContents()
            pb.setString(s, forType: .string)
            return items
        }
        key("v", .maskCommand)
        usleep(500_000)
        DispatchQueue.main.sync {
            let pb = NSPasteboard.general
            pb.clearContents()
            let items = saved.map { pairs -> NSPasteboardItem in
                let it = NSPasteboardItem()
                for (t, d) in pairs { it.setData(d, forType: t) }
                return it
            }
            if !items.isEmpty { pb.writeObjects(items) }
        }
    }
}
