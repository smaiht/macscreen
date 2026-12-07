// Floating test window for checking macscreen input without touching real windows.
// Build & run:  swiftc -O -o /tmp/mstarget tools/target.swift && /tmp/mstarget [anim] [noise]
// Prints JSON lines: where its content is on screen (points, top-left origin; ×2 = macscreen px),
// and every mouse/key/scroll event, text change and Space switch it sees.
// Top half: event view. Bottom half: scrollable editable text (has an Edit menu, so ⌘V works).
// anim: moving stripes (screen keeps changing, light frames); anim noise: hard-to-compress frames.
import AppKit

func out(_ s: String) { print(s); fflush(stdout) }

final class V: NSView {
    var anim = false, phase = 0.0
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    func p(_ e: NSEvent) -> String {
        let l = e.locationInWindow
        return String(format: "\"win\":[%.0f,%.0f],\"clicks\":%d,\"d\":[%.1f,%.1f],\"mods\":%lu", l.x, l.y, e.clickCount, e.deltaX, e.deltaY, e.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
    }
    override func mouseDown(with e: NSEvent) { out("{\"ev\":\"down\",\(p(e))}") }
    override func mouseDragged(with e: NSEvent) { out("{\"ev\":\"dragged\",\(p(e))}") }
    override func mouseUp(with e: NSEvent) { out("{\"ev\":\"up\",\(p(e))}") }
    override func rightMouseDown(with e: NSEvent) { out("{\"ev\":\"rdown\",\(p(e))}") }
    override func rightMouseUp(with e: NSEvent) { out("{\"ev\":\"rup\",\(p(e))}") }
    override func keyDown(with e: NSEvent) { out("{\"ev\":\"key\",\"code\":\(e.keyCode),\"chars\":\"\(e.charactersIgnoringModifiers ?? "")\",\"mods\":\(e.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)}") }
    override func draw(_ r: NSRect) {
        NSColor.systemTeal.setFill(); bounds.fill()
        if CommandLine.arguments.contains("noise") {   // hard-to-compress picture every frame
            for _ in 0..<600 {
                NSColor(calibratedHue: .random(in: 0...1), saturation: 1, brightness: .random(in: 0.3...1), alpha: 1).setFill()
                NSRect(x: .random(in: 0...bounds.width), y: .random(in: 0...bounds.height), width: 14, height: 14).fill()
            }
            return
        }
        if anim {   // moving stripes → the screen keeps changing (for stream tests)
            NSColor.black.setFill()
            let w = bounds.width
            for i in 0..<12 { NSRect(x: (Double(i) * 60 + phase).truncatingRemainder(dividingBy: w), y: 0, width: 20, height: bounds.height).fill() }
        }
    }
}

final class D: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var w: NSWindow!, v = V(), sv: NSScrollView!
    func applicationDidFinishLaunching(_ n: Notification) {
        let scr = NSScreen.main!.frame
        let sz = NSSize(width: 500, height: 600)
        w = NSWindow(contentRect: NSRect(x: 200, y: scr.height - 150 - sz.height, width: sz.width, height: sz.height),
                     styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "macscreen input test"
        w.level = .floating
        let root = NSView(frame: NSRect(origin: .zero, size: sz))
        v.frame = NSRect(x: 0, y: 300, width: 500, height: 300)          // top half: events
        sv = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 300)) // bottom half: scrollable text
        sv.hasVerticalScroller = true
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
        tv.string = (1...400).map { "строка \($0)" }.joined(separator: "\n")
        tv.isEditable = true
        sv.documentView = tv
        sv.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: sv.contentView, queue: .main) { [weak self] _ in
            guard let self else { return }
            out(String(format: "{\"ev\":\"scrolled\",\"originY\":%.0f}", self.sv.contentView.bounds.origin.y))
        }
        NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: tv, queue: .main) { _ in
            let ns = tv.string as NSString, c = tv.selectedRange().location, from = max(0, c - 30)
            out("{\"ev\":\"text\",\"beforeCaret\":\"\(ns.substring(with: NSRange(location: from, length: c - from)).replacingOccurrences(of: "\n", with: "⏎"))\"}")
        }
        root.addSubview(v); root.addSubview(sv)
        w.contentView = root
        w.delegate = self
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(v)
        NSApp.activate(ignoringOtherApps: true)
        // scroll the text to the middle so both directions are visible
        tv.scroll(NSPoint(x: 0, y: 2000))
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            out("{\"ev\":\"spaceChanged\",\"onActiveSpace\":\(self?.w.isOnActiveSpace ?? false)}")
        }
        if CommandLine.arguments.contains("anim") {
            v.anim = true
            Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.v.phase += 3; self?.v.needsDisplay = true }
        }
        NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { e in
            let l = e.locationInWindow
            out(String(format: "{\"ev\":\"scrollEv\",\"win\":[%.0f,%.0f],\"sdy\":%.1f,\"dy\":%.1f,\"precise\":%@,\"inverted\":%@,\"phase\":%lu,\"mphase\":%lu}", l.x, l.y, e.scrollingDeltaY, e.deltaY, e.hasPreciseScrollingDeltas ? "true" : "false", e.isDirectionInvertedFromDevice ? "true" : "false", e.phase.rawValue, e.momentumPhase.rawValue))
            return e
        }
        report("ready")
    }
    func report(_ ev: String) {
        let f = w.frame, scr = NSScreen.main!.frame, c = w.contentLayoutRect
        out(String(format: "{\"ev\":\"%@\",\"contentTL\":[%.0f,%.0f],\"frameTL\":[%.0f,%.0f],\"key\":%@}", ev,
                   f.minX + c.minX, scr.height - (f.minY + c.maxY), f.minX, scr.height - f.maxY, w.isKeyWindow ? "true" : "false"))
    }
    func windowDidMove(_ n: Notification) { report("moved") }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let mainMenu = NSMenu(), editItem = NSMenuItem(), editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editItem.submenu = editMenu
mainMenu.addItem(NSMenuItem()); mainMenu.addItem(editItem)
app.mainMenu = mainMenu
let d = D()
app.delegate = d
app.run()
