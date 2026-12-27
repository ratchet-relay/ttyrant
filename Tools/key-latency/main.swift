// Times a key press until its character is on screen, in two apps, from the
// outside: posts the key as a keyboard would and watches the screen.
//
//   Tools/key-latency.sh --self-test          checks the picture reading, no screen used
//   Tools/key-latency.sh --check              says which permissions and apps it finds
//   Tools/key-latency.sh TTYrantDev Terminal  measures; takes over the screen for over a minute
//
// Give both windows the same size, display and font size, and an empty prompt.
// Compare the difference between the apps: the times themselves change from
// run to run with whatever else the Mac is doing.
//
// It types only "x" and Delete, and stops when another window comes to the
// front. It leaves the installed TTYrant alone, as work may be running in it.
import AppKit
import ApplicationServices
import ScreenCaptureKit

func fail(_ text: String) -> Never { print("Stopped: \(text)"); exit(1) }

// MARK: Reading the picture

/// BGRA pixels.
struct Picture {
    let base: UnsafePointer<UInt8>, width: Int, height: Int, rowBytes: Int
    func copy() -> [UInt8] { Array(UnsafeBufferPointer(start: base, count: rowBytes * height)) }
}

/// Knows where the n-th typed character's cell is, and whether the cursor has moved past it.
struct Line {
    var rows: Range<Int>, edge10: Double, cell: Double, empty: [UInt8]

    static func differs(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>) -> Bool {
        abs(Int(a[0]) - Int(b[0])) + abs(Int(a[1]) - Int(b[1])) + abs(Int(a[2]) - Int(b[2])) > 60
    }

    /// The rows around the one that changed most.
    static func changedRows(_ a: [UInt8], _ b: [UInt8], _ p: (width: Int, height: Int, rowBytes: Int)) -> Range<Int>? {
        var counts = [Int](repeating: 0, count: p.height)
        a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in
            for y in 0..<p.height { for x in 0..<p.width {
                let i = y * p.rowBytes + x * 4
                if differs(a.baseAddress! + i, b.baseAddress! + i) { counts[y] += 1 }
            } }
        } }
        guard let top = counts.indices.max(by: { counts[$0] < counts[$1] }), counts[top] > 0 else { return nil }
        var low = top, high = top
        while low > 0, counts[low - 1] > 0 { low -= 1 }
        while high < p.height - 1, counts[high + 1] > 0 { high += 1 }
        return low..<(high + 1)
    }

    /// Where the widest changed stretch in `rows` ends.
    static func rightEdge(_ a: [UInt8], _ b: [UInt8], rows: Range<Int>, _ p: (width: Int, height: Int, rowBytes: Int)) -> Int? {
        var best: (Int, Int)?, open: (Int, Int)?
        for x in 0..<p.width {
            let hit = rows.contains { y in
                let i = y * p.rowBytes + x * 4
                return a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in differs(a.baseAddress! + i, b.baseAddress! + i) } }
            }
            guard hit else { continue }
            if let o = open, x - o.1 <= 24 { open = (o.0, x) } else { open = (x, x) }
            if best == nil || open!.1 - open!.0 > best!.1 - best!.0 { best = open }
        }
        return best?.1
    }

    /// The edge with the cursor on: the furthest of several pictures.
    static func rightEdge(_ a: [UInt8], _ pictures: [[UInt8]], rows: Range<Int>, _ p: (width: Int, height: Int, rowBytes: Int)) -> Int? {
        pictures.compactMap { rightEdge(a, $0, rows: rows, p) }.max()
    }

    /// Whether the cursor stands past character `n` (counted from 1). A blink never reaches there.
    func shows(_ n: Int, in p: Picture) -> Bool {
        let before = edge10 + Double(n - 11) * cell
        let from = Int(before + 0.3 * cell), to = min(Int(before + cell), p.width - 1)
        guard from <= to else { return false }
        var changed = 0
        return empty.withUnsafeBufferPointer { empty in
            for y in rows { for x in from...to {
                let i = y * p.rowBytes + x * 4
                if Self.differs(p.base + i, empty.baseAddress! + i) { changed += 1; if changed >= 4 { return true } }
            } }
            return false
        }
    }
}

// MARK: Watching the screen

final class Screen: NSObject, SCStreamOutput, SCStreamDelegate {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var line: Line?
    private var waiting: [Int: UInt64] = [:]
    private var found: [Double] = []
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "screen", qos: .userInteractive)

    static let toMilliseconds: Double = {
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e6
    }()

    func start(window: CGRect) {
        let ready = DispatchSemaphore(value: 0)
        var problem: String?
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            guard let display = content?.displays.first(where: { $0.frame.contains(CGPoint(x: window.midX, y: window.midY)) }) else {
                problem = error?.localizedDescription ?? "no display holds the window"; ready.signal(); return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let area = window.intersection(display.frame).offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            let c = SCStreamConfiguration()
            c.sourceRect = area
            c.width = Int(area.width * CGFloat(filter.pointPixelScale))
            c.height = Int(area.height * CGFloat(filter.pointPixelScale))
            c.pixelFormat = kCVPixelFormatType_32BGRA
            c.minimumFrameInterval = .zero
            c.queueDepth = 8
            c.showsCursor = false
            let stream = SCStream(filter: filter, configuration: c, delegate: self)
            self.stream = stream
            do { try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue) } catch { problem = "\(error)" }
            stream.startCapture { if let e = $0 { problem = e.localizedDescription }; ready.signal() }
        }
        ready.wait()
        if let problem { fail("cannot watch the screen: \(problem)") }
    }

    func stop() {
        let done = DispatchSemaphore(value: 0)
        stream?.stopCapture { _ in done.signal() }
        done.wait()
        lock.withLock { latest = nil; line = nil; waiting = [:] }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
            let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue,
            let shown = info[.displayTime] as? UInt64, let buffer = sample.imageBuffer
        else { return }
        lock.withLock {
            latest = buffer
            guard let line, !waiting.isEmpty else { return }
            Self.read(buffer) { picture in
                for (n, pressed) in waiting where shown > pressed && line.shows(n, in: picture) {
                    found.append(Double(shown - pressed) * Self.toMilliseconds)
                    waiting[n] = nil
                }
            }
        }
    }

    static func read<T>(_ buffer: CVPixelBuffer, _ body: (Picture) -> T) -> T {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        return body(Picture(
            base: CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self), width: CVPixelBufferGetWidth(buffer),
            height: CVPixelBufferGetHeight(buffer), rowBytes: CVPixelBufferGetBytesPerRow(buffer)))
    }

    func snapshot() -> ([UInt8], (width: Int, height: Int, rowBytes: Int)) {
        guard let buffer = lock.withLock({ latest }) else { fail("no picture of the window arrived") }
        return Self.read(buffer) { ($0.copy(), ($0.width, $0.height, $0.rowBytes)) }
    }

    func use(_ line: Line) { lock.withLock { self.line = line } }
    func expect(_ n: Int, pressed: UInt64) { lock.withLock { waiting[n] = pressed } }
    /// The times found and how many keys were never seen.
    func collect() -> ([Double], Int) {
        lock.withLock { defer { found = []; waiting = [:] }; return (found, waiting.count) }
    }
}

// MARK: The apps

struct Target { let name: String, pid: pid_t, window: CGWindowID, frame: CGRect }

/// The ordinary windows on screen, front first.
func windows() -> [(pid: pid_t, id: CGWindowID, frame: CGRect)] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { w in
        guard w[kCGWindowLayer as String] as? Int == 0, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
            let pid = w[kCGWindowOwnerPID as String] as? pid_t, let id = w[kCGWindowNumber as String] as? CGWindowID,
            let bounds = w[kCGWindowBounds as String], let frame = CGRect(dictionaryRepresentation: bounds as! CFDictionary)
        else { return nil }
        return (pid, id, frame)
    }
}

func app(_ name: String) -> NSRunningApplication? {
    NSWorkspace.shared.runningApplications.first {
        $0.activationPolicy == .regular && $0.bundleIdentifier != "com.ttyrant.TTYrant"
            && ($0.localizedName == name || $0.executableURL?.lastPathComponent == name)
    }
}

func press(_ key: CGKeyCode, _ text: String?, in target: Target) -> UInt64 {
    guard let front = windows().first, front.pid == target.pid, front.id == target.window else {
        fail("\(target.name)'s window is no longer in front; nothing more was typed")
    }
    let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true)!
    let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)!
    for event in [down, up] {
        event.flags = []
        if let text { event.keyboardSetUnicodeString(stringLength: text.utf16.count, unicodeString: Array(text.utf16)) }
    }
    let now = mach_absolute_time()
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
    return now
}

func pause(_ ms: Double) { usleep(UInt32(ms * 1000)) }
func erase(_ count: Int, in target: Target) {
    for _ in 0..<count { _ = press(51, nil, in: target); pause(12) }
    pause(300)
}
func typeX(_ count: Int, in target: Target) {
    for _ in 0..<count { _ = press(7, "x", in: target); pause(25) }
    pause(350)
}

/// Pictures over a second and a half, so that one of them has a blinking cursor in it.
func blinkPeriod(_ screen: Screen) -> [[UInt8]] {
    (0..<8).map { _ in pause(190); return screen.snapshot().0 }
}

/// One round: slow keys, then a burst.
func measure(_ target: Target) -> (slow: ([Double], Int), burst: ([Double], Int)) {
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(target.pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    pause(700)
    let screen = Screen()
    screen.start(window: target.frame)
    pause(400)
    let (empty, size) = screen.snapshot()
    typeX(10, in: target)
    let tens = blinkPeriod(screen)
    typeX(10, in: target)
    let twenties = blinkPeriod(screen)
    erase(20, in: target)
    guard let rows = Line.changedRows(tens[0], twenties[0], size), let e10 = Line.rightEdge(empty, tens, rows: rows, size),
        let e20 = Line.rightEdge(empty, twenties, rows: rows, size), case let cell = Double(e20 - e10) / 10, cell > 6, cell < 90
    else { fail("could not find the typed characters in \(target.name); is it at an empty prompt?") }
    screen.use(Line(rows: rows, edge10: Double(e10), cell: cell, empty: empty))

    func run(_ count: Int, _ gap: ClosedRange<Double>) -> ([Double], Int) {
        for n in 1...count {
            // Asked for right after the press: no frame can hold the key sooner.
            screen.expect(n, pressed: press(7, "x", in: target))
            pause(.random(in: gap))
        }
        pause(300)
        let result = screen.collect()
        erase(count, in: target)
        return result
    }
    let slow = run(30, 180...260)
    let burst = run(40, 35...55)
    screen.stop()
    return (slow, burst)
}

// MARK: Results

func at(_ q: Double, _ v: [Double]) -> Double { let s = v.sorted(); return s[min(s.count - 1, Int(q * Double(s.count)))] }

/// The difference of the medians, and the range 95% of resamples fall in.
func difference(_ a: [Double], _ b: [Double]) -> (Double, Double, Double) {
    let d = (0..<4000).map { _ in
        at(0.5, a.map { _ in a.randomElement()! }) - at(0.5, b.map { _ in b.randomElement()! })
    }
    return (at(0.5, a) - at(0.5, b), at(0.025, d), at(0.975, d))
}

func selfTest() {
    let w = 900, h = 120, rowBytes = w * 4 + 64
    func draw(_ n: Int, cursor: Bool = true) -> [UInt8] {
        var p = [UInt8](repeating: 20, count: rowBytes * h)
        func fill(_ xs: Range<Int>, _ ys: Range<Int>, _ v: UInt8) { for y in ys { for x in xs { for c in 0..<3 { p[y * rowBytes + x * 4 + c] = v } } } }
        fill(30..<90, 50..<64, 180)
        for i in 0..<n { fill((100 + i * 16 + 3)..<(100 + i * 16 + 13), 52..<64, 200) }
        if cursor { fill((100 + n * 16)..<(100 + n * 16 + 16), 42..<74, 230) }
        return p
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "ok  " : "FAIL", what); if !ok { exit(1) } }
    let size = (width: w, height: h, rowBytes: rowBytes), empty = draw(0)
    let rows = Line.changedRows(draw(10), draw(20), size)!
    check(rows == 42..<74, "finds the line")
    let e10 = Line.rightEdge(empty, draw(10), rows: rows, size)!, e20 = Line.rightEdge(empty, draw(20), rows: rows, size)!
    check(e20 - e10 == 160, "finds the width of a cell")
    let blinking = Line.rightEdge(empty, [draw(10, cursor: false), draw(10), draw(10, cursor: false)], rows: rows, size)
    check(blinking == e10, "a blinking cursor does not change the width")
    let line = Line(rows: rows, edge10: Double(e10), cell: 16, empty: empty)
    func shows(_ n: Int, _ p: [UInt8]) -> Bool { p.withUnsafeBufferPointer { line.shows(n, in: Picture(base: $0.baseAddress!, width: w, height: h, rowBytes: rowBytes)) } }
    check((1...40).allSatisfy { !shows($0, draw($0 - 1)) }, "a key not drawn yet is not seen")
    check((1...40).allSatisfy { shows($0, draw($0)) }, "a key drawn is seen")
    check((1...40).allSatisfy { !shows($0, draw($0 - 1, cursor: false)) }, "a cursor blink is not taken for a key")
    let (d, low, high) = difference((0..<60).map { 20 + Double($0 % 8) }, (0..<60).map { 12 + Double($0 % 8) })
    check(d == 8 && low <= 8 && high >= 8 && low > 4, "a difference of 8 ms is found")
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--self-test"] { selfTest(); exit(0) }
let screenAllowed = CGPreflightScreenCaptureAccess(), keysAllowed = CGPreflightPostEventAccess() && AXIsProcessTrusted()
if arguments == ["--check"] {
    print("Screen Recording:", screenAllowed ? "allowed" : "not allowed", "| Accessibility:", keysAllowed ? "allowed" : "not allowed")
    for name in ["TTYrantDev", "Terminal"] { print(name, app(name) == nil ? "is not running" : "is running") }
    exit(0)
}
guard arguments.count == 2 else { fail("usage: key-latency --self-test | --check | <app> <app>") }
guard screenAllowed, keysAllowed else {
    if !screenAllowed { CGRequestScreenCaptureAccess() }
    if !keysAllowed { CGRequestPostEventAccess() }
    fail("allow Screen Recording and Accessibility for the app this runs in, reopen that app, and run it again")
}
let host = windows().first?.id
var targets: [Target] = []
for name in arguments {
    guard let running = app(name) else { fail("\(name) is not running") }
    print("Click the \(name) window to test, at an empty prompt. Waiting a minute…")
    var chosen: Target?, saidHost = false
    for _ in 0..<600 where chosen == nil {
        pause(100)
        if !saidHost, let front = windows().first, front.pid == running.processIdentifier, front.id == host {
            print("  This runs in the \(name) window in front, so that one cannot be tested. Open another and click it.")
            saidHost = true
        }
        if let front = windows().first, front.pid == running.processIdentifier, front.id != host {
            chosen = Target(name: name, pid: front.pid, window: front.id, frame: front.frame)
        }
    }
    guard let chosen else {
        let front = windows().first
        let owner = front.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.localizedName } ?? "no app"
        fail("no \(name) window came to the front; the one in front is \(front?.id == host ? "the one this runs in" : "of \(owner)")")
    }
    print("  \(name): \(Int(chosen.frame.width)) x \(Int(chosen.frame.height))")
    targets.append(chosen)
}
let (first, second) = (targets[0].frame.size, targets[1].frame.size)
if abs(first.width - second.width) > 40 || abs(first.height - second.height) > 40 { fail("make the two windows the same size") }
print("Hands off the keyboard and mouse until the results are here, a little over a minute.")
pause(2000)

var slow: [[Double]] = [[], []], burst: [[Double]] = [[], []], missed = [0, 0]
// Turned around the second time, so that neither app always goes first.
for i in [0, 1, 1, 0] {
    let result = measure(targets[i])
    slow[i] += result.slow.0; burst[i] += result.burst.0
    missed[i] += result.slow.1 + result.burst.1
}
for (title, times) in [("Single keys", slow), ("Bursts", burst)] {
    print("\n\(title), ms from key to screen")
    for i in 0...1 {
        guard !times[i].isEmpty else { fail("no key was seen in \(targets[i].name)") }
        print(String(format: "  %@: median %.1f, 10%% %.1f, 90%% %.1f, n=%d", targets[i].name, at(0.5, times[i]), at(0.1, times[i]), at(0.9, times[i]), times[i].count))
    }
    let (d, low, high) = difference(times[0], times[1])
    print(String(format: "  %@ minus %@: %+.1f ms (95%%: %+.1f to %+.1f)", targets[0].name, targets[1].name, d, low, high))
}
print("\nKeys never seen: \(targets[0].name) \(missed[0]), \(targets[1].name) \(missed[1])")
