// Black-box UI driver for scripts/perf/ide-perf.py. It works on any macOS app:
// CGEvent for input, ScreenCaptureKit for what reached the screen and when.
//
// Protocol: one JSON command per stdin line, one JSON reply per stdout line.
// A reply without "ok": true is a failed measurement. No reply here ever
// stands for a zero: a wait that saw nothing returns an error naming it.
//
// Run with PERF_TARGET=1 it is instead the calibration app: a window that
// answers keys and scrolls with a delay we choose, so the rig can be checked
// against a known answer.

import AppKit
import ApplicationServices
import Darwin
import IOKit.pwr_mgt
import ScreenCaptureKit

struct Failure: Error { let message: String; init(_ message: String) { self.message = message } }

func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func ms(_ from: UInt64, _ to: UInt64) -> Double { (Double(to) - Double(from)) / 1_000_000 }
let timebase: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom)
}()
func ticksToNs(_ ticks: UInt64) -> UInt64 { UInt64(Double(ticks) * timebase) }
func sleepUntil(_ deadlineNs: UInt64) {
    let now = nowNs()
    if deadlineNs > now { usleep(UInt32((deadlineNs - now) / 1_000)) }
}

// MARK: - Screen changes

/// One displayed frame whose pixels differ from the frame before it.
struct Change {
    let ns: UInt64
    let box: CGRect
    let pixels: Int
    /// How much text the watched area held in this frame, or nil when the
    /// change did not cover a good part of that area.
    let text: Int?
    /// Where the watched line ended in this frame.
    let lineEnd: Int?
    /// A blinking bar caret is a few points wide. Anything wider is content.
    var isContent: Bool { box.width > 4 }
    /// Too big for a block caret, such as an idle terminal's. Only changes
    /// this size keep the screen from counting as still.
    var isLarge: Bool { pixels > 300 }
}

/// Captures every window that belongs to an app started after `start()`.
/// Excluding apps instead of including one means the launch itself, and any
/// helper process that draws a panel, is seen from its first frame.
final class ScreenWatcher: NSObject, SCStreamOutput, SCStreamDelegate, SCRecordingOutputDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "perf.frames", qos: .userInteractive)
    private let lock = NSCondition()
    private var changes: [Change] = []
    private var stopped: String?
    private var previous: CVPixelBuffer?
    private(set) var frames = 0
    private var textArea: CGRect?, line: CGRect?
    private var recording: SCRecordingOutput?

    /// Records the screen to a movie at `path`, or stops when it is nil.
    func record(to path: String?) throws {
        if let recording { try stream?.removeRecordingOutput(recording) }
        recording = nil
        guard let path else { return }
        try? FileManager.default.removeItem(atPath: path)
        let options = SCRecordingOutputConfiguration()
        options.outputURL = URL(fileURLWithPath: path)
        let output = SCRecordingOutput(configuration: options, delegate: self)
        try stream?.addRecordingOutput(output)
        recording = output
    }

    /// The display in full resolution. The stream itself runs at 1x.
    func saveSharp(_ path: String) throws {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<CGImage, Error>?
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else { throw Failure("no main display") }
                let config = SCStreamConfiguration()
                config.width = CGDisplayCopyDisplayMode(display.displayID)?.pixelWidth ?? display.width
                config.height = CGDisplayCopyDisplayMode(display.displayID)?.pixelHeight ?? display.height
                config.showsCursor = true
                result = .success(try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: config))
            } catch { result = .failure(error) }
            done.signal()
        }
        guard done.wait(timeout: .now() + 10) == .success, let result else { throw Failure("no screenshot in 10 s") }
        guard let data = NSBitmapImageRep(cgImage: try result.get()).representation(using: .png, properties: [:]) else { throw Failure("no PNG") }
        try data.write(to: URL(fileURLWithPath: path))
    }

    /// From now on, note whether each change filled `area` with text.
    func watchText(in area: CGRect?) { queue.sync { textArea = area } }

    /// Watches where one line of text ends, and returns where it ends now.
    func watchLine(in area: CGRect?) -> Int? {
        queue.sync {
            line = area
            guard let area, let previous else { return nil }
            return Self.end(previous, of: area)
        }
    }

    func start() throws {
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
                    throw Failure("no main display to capture")
                }
                let filter = SCContentFilter(
                    display: display, excludingApplications: content.applications, exceptingWindows: []
                )
                let config = SCStreamConfiguration()
                config.width = display.width
                config.height = display.height
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.minimumFrameInterval = .zero
                config.queueDepth = 8
                config.showsCursor = false
                config.ignoreShadowsDisplay = true
                let stream = SCStream(filter: filter, configuration: config, delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                try await stream.startCapture()
                self.stream = stream
            } catch { failure = error }
            done.signal()
        }
        guard done.wait(timeout: .now() + 10) == .success else { throw Failure("screen capture did not start in 10 s") }
        if let failure { throw Failure("screen capture unavailable: \(failure.localizedDescription)") }
        // The first frame is the baseline every later one is compared with.
        let deadline = nowNs() + 3_000_000_000
        while queue.sync(execute: { frames }) == 0 {
            guard nowNs() < deadline else { throw Failure("no frames were captured") }
            usleep(5_000)
        }
    }

    func stop() {
        let done = DispatchSemaphore(value: 0)
        stream?.stopCapture { _ in done.signal() }
        _ = done.wait(timeout: .now() + 3)
        stream = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock(); stopped = error.localizedDescription; lock.broadcast(); lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let shown = info[.displayTime] as? UInt64,
              let pixels = buffer.imageBuffer else { return }
        frames += 1
        defer { previous = pixels }
        guard let previous, let found = Self.difference(previous, pixels) else { return }
        var text: Int?
        if let textArea, found.box.intersection(textArea).height * found.box.intersection(textArea).width >= textArea.width * textArea.height / 4 {
            text = Self.edges(pixels, in: textArea)
        }
        let lineEnd = line.map { Self.end(pixels, of: $0) }
        lock.lock()
        changes.append(Change(ns: ticksToNs(shown), box: found.box, pixels: found.pixels, text: text, lineEnd: lineEnd))
        lock.broadcast()
        lock.unlock()
    }

    /// Sharp steps between neighbouring pixels: thousands in text, none in a
    /// cleared or plain view.
    private static func edges(_ frame: CVPixelBuffer, in area: CGRect) -> Int {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return 0 }
        let bounds = area.intersection(CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame)))
        var count = 0
        for y in Int(bounds.minY)..<Int(bounds.maxY) {
            let row = (base + y * CVPixelBufferGetBytesPerRow(frame)).assumingMemoryBound(to: UInt8.self)
            for x in Int(bounds.minX)..<Int(bounds.maxX) - 1
            where abs(Int(row[x * 4 + 1]) - Int(row[x * 4 + 5])) > 60 { count += 1 }
        }
        return count
    }

    /// The last column that differs from the plain background at the far right.
    private static func end(_ frame: CVPixelBuffer, of area: CGRect) -> Int {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return 0 }
        let bounds = area.intersection(CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame)))
        var last = 0
        for y in Int(bounds.minY)..<Int(bounds.maxY) {
            let row = (base + y * CVPixelBufferGetBytesPerRow(frame)).assumingMemoryBound(to: UInt8.self)
            var x = Int(bounds.maxX) - 1
            let plain = Int(row[x * 4 + 1])
            while x > max(last, Int(bounds.minX)), abs(Int(row[x * 4 + 1]) - plain) <= 60 { x -= 1 }
            last = max(last, x)
        }
        return last
    }

    private static func difference(_ old: CVPixelBuffer, _ new: CVPixelBuffer) -> (box: CGRect, pixels: Int)? {
        CVPixelBufferLockBaseAddress(old, .readOnly)
        CVPixelBufferLockBaseAddress(new, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(old, .readOnly)
            CVPixelBufferUnlockBaseAddress(new, .readOnly)
        }
        guard let oldBase = CVPixelBufferGetBaseAddress(old), let newBase = CVPixelBufferGetBaseAddress(new) else { return nil }
        let width = CVPixelBufferGetWidth(new), height = CVPixelBufferGetHeight(new)
        let oldStride = CVPixelBufferGetBytesPerRow(old), newStride = CVPixelBufferGetBytesPerRow(new)
        var left = width, right = -1, top = -1, bottom = -1, pixels = 0
        for row in 0..<height {
            let a = oldBase + row * oldStride, b = newBase + row * newStride
            if memcmp(a, b, width * 4) == 0 { continue }
            if top < 0 { top = row }
            bottom = row
            let x = a.assumingMemoryBound(to: UInt32.self), y = b.assumingMemoryBound(to: UInt32.self)
            var column = 0
            while column < left, x[column] == y[column] { column += 1 }
            left = min(left, column)
            column = width - 1
            while column > right, x[column] == y[column] { column -= 1 }
            right = max(right, column)
            // Counting stops mattering once the change is clearly not a caret.
            if pixels <= 300 { for at in 0..<width where x[at] != y[at] { pixels += 1 } }
        }
        guard top >= 0 else { return nil }
        return (CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1), pixels)
    }

    /// Content changes shown after `since` that touch `region`.
    func contentChanges(since: UInt64, in region: CGRect? = nil) -> [Change] {
        lock.lock(); defer { lock.unlock() }
        return changes.reversed().prefix { $0.ns > since }
            .filter { $0.isContent && (region?.intersects($0.box) ?? true) }.reversed()
    }

    func firstChange(after since: UInt64, in region: CGRect?, timeoutMs: Double) throws -> Change? {
        let deadline = Date(timeIntervalSinceNow: timeoutMs / 1_000)
        while true {
            if let found = contentChanges(since: since, in: region).first { return found }
            lock.lock()
            let reason = stopped
            let more = reason == nil && lock.wait(until: deadline)
            lock.unlock()
            if let reason { throw Failure("screen capture stopped: \(reason)") }
            if !more { return contentChanges(since: since, in: region).first }
        }
    }

    /// Time of the last content change once the screen has been still for `quietMs`.
    func settle(after since: UInt64, quietMs: Double, timeoutMs: Double) throws -> UInt64 {
        let deadline = nowNs() + UInt64(timeoutMs * 1_000_000)
        while true {
            let last = contentChanges(since: since).last(where: \.isLarge)?.ns ?? since
            if ms(last, nowNs()) >= quietMs { return last }
            if nowNs() > deadline { throw Failure("the window was still changing after \(Int(timeoutMs)) ms") }
            usleep(10_000)
        }
    }

    /// How many clearly different hues the text in `area` uses.
    /// How much text an area shows now.
    func edges(in area: CGRect) throws -> Int {
        guard let frame = queue.sync(execute: { previous }) else { throw Failure("no frame to read") }
        return Self.edges(frame, in: area)
    }

    func hues(in area: CGRect) throws -> Int {
        guard let frame = queue.sync(execute: { previous }) else { throw Failure("no frame to read") }
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return 0 }
        let stride = CVPixelBufferGetBytesPerRow(frame)
        let bounds = area.intersection(CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame)))
        var counts = [Int](repeating: 0, count: 6)
        for y in Int(bounds.minY)..<Int(bounds.maxY) {
            let row = (base + y * stride).assumingMemoryBound(to: UInt8.self)
            for x in Int(bounds.minX)..<Int(bounds.maxX) {
                let blue = Double(row[x * 4]), green = Double(row[x * 4 + 1]), red = Double(row[x * 4 + 2])
                let high = max(red, green, blue), chroma = high - min(red, green, blue)
                guard chroma > 70 else { continue }
                let hue = high == red ? (green - blue) / chroma : high == green ? 2 + (blue - red) / chroma : 4 + (red - green) / chroma
                counts[Int((hue + 6.5).truncatingRemainder(dividingBy: 6))] += 1
            }
        }
        return counts.filter { $0 > 150 }.count
    }

    /// The brightness of each point of an area, one byte each.
    func gray(in area: CGRect) throws -> (width: Int, height: Int, bytes: [UInt8]) {
        guard let frame = queue.sync(execute: { previous }) else { throw Failure("no frame to read") }
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let bounds = area.integral
        guard let base = CVPixelBufferGetBaseAddress(frame),
              CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame)).contains(bounds) else {
            throw Failure("the area is off the screen")
        }
        var bytes: [UInt8] = []
        for y in Int(bounds.minY)..<Int(bounds.maxY) {
            let row = (base + y * CVPixelBufferGetBytesPerRow(frame)).assumingMemoryBound(to: UInt8.self)
            for x in Int(bounds.minX)..<Int(bounds.maxX) { bytes.append(row[x * 4 + 1]) }
        }
        return (Int(bounds.width), Int(bounds.height), bytes)
    }

    func savePNG(_ path: String) throws {
        guard let pixels = queue.sync(execute: { previous }) else { throw Failure("no frame to save") }
        let image = CIImage(cvPixelBuffer: pixels)
        guard let data = CIContext().pngRepresentation(of: image, format: .BGRA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else {
            throw Failure("frame could not be encoded")
        }
        try data.write(to: URL(fileURLWithPath: path))
    }
}

// MARK: - Host and process state

func hostState() -> [String: Any] {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
    let mode = CGDisplayCopyDisplayMode(CGMainDisplayID())
    return [
        "has_session": !session.isEmpty,
        "locked": (session["CGSSessionScreenIsLocked"] as? Int ?? 0) != 0,
        "display_asleep": CGDisplayIsAsleep(CGMainDisplayID()) != 0,
        "screen_recording": CGPreflightScreenCaptureAccess(),
        "accessibility": AXIsProcessTrusted() && CGPreflightPostEventAccess(),
        "refresh_hz": mode?.refreshRate ?? 0,
        "display_points": [mode?.width ?? 0, mode?.height ?? 0],
        "display_pixels": [mode?.pixelWidth ?? 0, mode?.pixelHeight ?? 0],
        // Input by a person. Read before the driver posts any of its own.
        "seconds_since_input": CGEventSource.secondsSinceLastEventType(
            .hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    ]
}

func assertHostCanMeasure() throws {
    let state = hostState()
    if state["has_session"] as? Bool != true { throw Failure("no GUI session") }
    if state["locked"] as? Bool != false { throw Failure("the screen is locked") }
    if state["display_asleep"] as? Bool != false { throw Failure("the display is asleep") }
    if state["screen_recording"] as? Bool != true { throw Failure("Screen Recording is not granted") }
    if state["accessibility"] as? Bool != true { throw Failure("Accessibility is not granted") }
}

/// The process macOS holds responsible for another. It finds what a parent
/// chain loses: detached helpers and XPC services started for the app.
let responsiblePid: (@convention(c) (pid_t) -> pid_t)? = {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
}()

func processTree(_ root: pid_t) -> [pid_t] {
    var pids = [pid_t](repeating: 0, count: 8_192)
    let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
    var parents: [pid_t: pid_t] = [:]
    for pid in pids.prefix(max(0, count)) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size { parents[pid] = pid_t(info.pbi_ppid) }
    }
    var tree = [root] + parents.keys.filter { $0 != root && responsiblePid?($0) == root }, index = 0
    while index < tree.count {
        tree += parents.filter { $0.value == tree[index] && !tree.contains($0.key) }.keys
        index += 1
    }
    return tree
}

func resourceUsage(_ pid: pid_t) -> rusage_info_v4? {
    var usage = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return status == 0 ? usage : nil
}

/// Cumulative counters. The caller subtracts two readings.
func usage(_ root: pid_t) throws -> [String: Any] {
    guard let main = resourceUsage(root) else { throw Failure("the app is not running") }
    var cpu = 0.0, footprint = 0.0, wakeups = 0.0, processes = 0
    for pid in processTree(root) {
        guard let one = pid == root ? main : resourceUsage(pid) else { continue }
        // Include exited children, or a short-lived helper's work would vanish
        // from the app and reappear as somebody else's load.
        cpu += Double(ticksToNs(one.ri_user_time + one.ri_system_time + one.ri_child_user_time + one.ri_child_system_time)) / 1e9
        footprint += Double(one.ri_phys_footprint)
        wakeups += Double(one.ri_pkg_idle_wkups + one.ri_interrupt_wkups + one.ri_child_pkg_idle_wkups + one.ri_child_interrupt_wkups)
        processes += 1
    }
    let own = resourceUsage(getpid()).map { Double(ticksToNs($0.ri_user_time + $0.ri_system_time)) / 1e9 } ?? 0
    var load = host_cpu_load_info()
    var size = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &load) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
            host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &size)
        }
    }
    guard status == KERN_SUCCESS else { throw Failure("host CPU load is unreadable") }
    let busyTicks = Double(load.cpu_ticks.0) + Double(load.cpu_ticks.1) + Double(load.cpu_ticks.3)
    return [
        "ns": nowNs(), "cpu_s": cpu, "main_cpu_s": Double(ticksToNs(main.ri_user_time + main.ri_system_time)) / 1e9,
        "footprint_mb": footprint / 1_048_576, "wakeups": wakeups, "processes": processes,
        // Everything that is neither the app nor this driver.
        "other_cpu_s": busyTicks / Double(sysconf(_SC_CLK_TCK)) - cpu - own
    ]
}

// MARK: - Input

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
    "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
    "l": 37, "j": 38, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48,
    " ": 49, "`": 50, "delete": 51, "escape": 53, "f5": 96, "f9": 101, "down": 125, "up": 126, "'": 39
]
/// What Shift makes of a key on the US layout, besides capital letters.
let shifted: [Character: String] = Dictionary(uniqueKeysWithValues: zip("!@#$%^&*()_+{}|:\"<>?~", "1234567890-=[]\\;',./`".map(String.init)))
let modifierFlags: [String: CGEventFlags] = [
    "cmd": .maskCommand, "shift": .maskShift, "option": .maskAlternate, "ctrl": .maskControl
]
let eventSource = CGEventSource(stateID: .hidSystemState)

/// Returns the moment just before the key went down.
@discardableResult
func press(_ chord: String) throws -> UInt64 {
    var flags: CGEventFlags = [], key = chord
    if chord.count > 1 {
        let parts = chord.components(separatedBy: "+")
        key = parts.last ?? ""
        for part in parts.dropLast() {
            guard let flag = modifierFlags[part] else { throw Failure("unknown modifier \(part)") }
            flags.insert(flag)
        }
    } else if let only = chord.first, let plain = only.isUppercase ? only.lowercased() : shifted[only] {
        flags = .maskShift
        key = plain
    }
    guard let code = keyCodes[key],
          let down = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) else {
        throw Failure("unknown key \(chord)")
    }
    down.flags = flags
    up.flags = flags
    let at = nowNs()
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
    return at
}

/// Where the driver last put the pointer.
var pointer: CGPoint?

func mouse(_ type: CGEventType, _ point: CGPoint, clicks: Int64 = 1) {
    pointer = point
    let event = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: type == .rightMouseDown || type == .rightMouseUp ? .right : .left)
    // Without this a click can inherit Command from the chord before it.
    event?.flags = []
    // A click count of zero, the default, does not move a text caret.
    if type != .mouseMoved { event?.setIntegerValueField(.mouseEventClickState, value: clicks) }
    event?.post(tap: .cghidEventTap)
}

// MARK: - Session

final class Session {
    private var watcher: ScreenWatcher?
    private var pid: pid_t = 0

    private func windows() -> [(owner: pid_t, layer: Int, frame: CGRect)] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { entry in
            guard let owner = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return (owner, layer, frame)
        }
    }

    /// The app's largest window, or an error if input would not reach it or a
    /// person could not see it.
    private func checkedWindow() throws -> CGRect {
        try assertHostCanMeasure()
        let all = windows()
        let area = { (frame: CGRect) in frame.width * frame.height }
        guard let main = all.filter({ $0.owner == pid && $0.layer == 0 }).max(by: { area($0.frame) < area($1.frame) }) else {
            throw Failure("the app has no window on screen")
        }
        // The list is ordered front to back; menu bar and Dock layers are 20 up.
        for window in all where window.layer >= 0 && window.layer < 20 && area(window.frame) > 100 {
            if window.owner == pid { break }
            if window.frame.intersects(main.frame) {
                let name = NSRunningApplication(processIdentifier: window.owner)?.localizedName ?? "process \(window.owner)"
                throw Failure("another app's window covers the app: \(name), \(window.frame)")
            }
        }
        if let pointer, let actual = CGEvent(source: nil)?.location,
           abs(actual.x - pointer.x) > 3 || abs(actual.y - pointer.y) > 3 {
            throw Failure("the pointer is not where the driver left it: at \(actual), left at \(pointer), window \(main.frame)")
        }
        guard NSRunningApplication(processIdentifier: pid)?.isActive == true else { throw Failure("the app is not frontmost") }
        return main.frame
    }

    private func live() throws -> ScreenWatcher {
        guard let watcher else { throw Failure("no app launched") }
        return watcher
    }

    private func point(_ value: Any?, in frame: CGRect) throws -> CGPoint {
        guard let at = value as? [Double], at.count == 2 else { throw Failure("expected a point as window fractions") }
        let target = CGPoint(x: frame.minX + at[0] * frame.width, y: frame.minY + at[1] * frame.height)
        // macOS would stop the pointer at the screen's edge, which looks like someone else's hand.
        guard CGDisplayBounds(CGMainDisplayID()).contains(target) else { throw Failure("the point \(target) is off the screen: the window is at \(frame)") }
        return target
    }

    // Commands ---------------------------------------------------------------

    /// With `capture: false` this needs no permission, and reports when the
    /// window server first listed a window instead of when content was shown.
    func launch(_ command: [String: Any]) throws -> [String: Any] {
        let capture = command["capture"] as? Bool ?? true
        if capture { try assertHostCanMeasure() }
        guard let path = command["app"] as? String, let bundle = Bundle(path: path),
              let executable = bundle.executableURL?.resolvingSymlinksInPath() else { throw Failure("not an app bundle") }
        // The workspace list lags an exit, so ask the kernel about each entry.
        if NSWorkspace.shared.runningApplications.contains(where: {
            kill($0.processIdentifier, 0) == 0 && ($0.executableURL?.resolvingSymlinksInPath() == executable
                || (bundle.bundleIdentifier != nil && $0.bundleIdentifier == bundle.bundleIdentifier))
        }) { throw Failure("a copy of the app is already running") }
        let watcher = ScreenWatcher()
        if capture {
            try watcher.start()
            self.watcher = watcher
        }
        let owners = Set(windows().map(\.owner))

        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.addsToRecentItems = false
        config.arguments = command["args"] as? [String] ?? []
        config.environment = command["env"] as? [String: String] ?? [:]
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var failure: Error?
        let finish: @Sendable (NSRunningApplication?, Error?) -> Void = { app, error in
            failure = error
            self.pid = app?.processIdentifier ?? 0
            done.signal()
        }
        let url = URL(fileURLWithPath: path)
        let opened = (command["open"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
        let start = nowNs()
        if opened.isEmpty {
            NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: finish)
        } else {
            NSWorkspace.shared.open(opened, withApplicationAt: url, configuration: config, completionHandler: finish)
        }
        // The window can arrive before the completion handler names its pid.
        var seen: [pid_t: UInt64] = [:]
        while !capture, failure == nil, pid == 0 || seen[pid] == nil, ms(start, nowNs()) < 60_000 {
            for window in windows() where window.layer == 0 && window.frame.width > 300 && !owners.contains(window.owner) {
                seen[window.owner] = seen[window.owner] ?? nowNs()
            }
            usleep(2_000)
        }
        guard done.wait(timeout: .now() + 60) == .success, failure == nil, pid > 0 else {
            throw Failure("launch failed: \(failure?.localizedDescription ?? "timed out")")
        }
        if !capture {
            guard let shown = seen[pid] else { throw Failure("no window appeared in 60 s") }
            usleep(3_000_000)  // Let launch work finish before the caller reads counters.
            return ["pid": pid, "start_ns": start, "window_ms": ms(start, shown)]
        }
        guard let first = try firstLargeChange(watcher, since: start, minArea: 100_000, timeoutMs: 60_000) else {
            throw Failure("no window content appeared in 60 s")
        }
        let settled = try watcher.settle(after: start, quietMs: 800, timeoutMs: 60_000)
        return ["pid": pid, "start_ns": start, "first_ms": ms(start, first.ns), "settle_ms": ms(start, settled)]
    }

    private func firstLargeChange(_ watcher: ScreenWatcher, since: UInt64, minArea: Double, timeoutMs: Double) throws -> Change? {
        let deadline = nowNs() + UInt64(timeoutMs * 1_000_000)
        var from = since
        while nowNs() < deadline {
            guard let next = try watcher.firstChange(after: from, in: nil, timeoutMs: ms(nowNs(), deadline)) else { return nil }
            if next.box.width * next.box.height >= minArea { return next }
            from = next.ns
        }
        return nil
    }

    /// Waits until the screen is still and the app answers a request, which
    /// its main thread must do. A frozen app also has a still screen, so
    /// stillness alone would call a freeze "finished".
    private func settle(_ watcher: ScreenWatcher, after since: UInt64, quietMs: Double, timeoutMs: Double) throws -> UInt64 {
        let app = AXUIElementCreateApplication(pid), deadline = nowNs() + UInt64(timeoutMs * 1_000_000)
        AXUIElementSetMessagingTimeout(app, Float(timeoutMs / 1_000))
        while true {
            let last = try watcher.settle(after: since, quietMs: quietMs, timeoutMs: max(0, ms(nowNs(), deadline)))
            let asked = nowNs()
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .cannotComplete || nowNs() > deadline {
                throw Failure("the app did not respond for \(Int(ms(asked, nowNs()))) ms")
            }
            if ms(asked, nowNs()) < 50 { return last }
        }
    }

    func frame(_ command: [String: Any]) throws -> [String: Any] {
        guard let size = command["size"] as? [Double], size.count == 2 else { throw Failure("expected a size") }
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &value) == .success, let value else {
            throw Failure("the app exposes no main window")
        }
        let window = value as! AXUIElement
        var origin = CGPoint(x: 60, y: 60), extent = CGSize(width: size[0], height: size[1])
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &extent)!)
        usleep(300_000)
        _ = try live().settle(after: nowNs() - 1, quietMs: 500, timeoutMs: 15_000)
        let actual = try checkedWindow()
        guard abs(actual.width - extent.width) < 2, abs(actual.height - extent.height) < 2 else {
            throw Failure("the window would not take \(Int(extent.width))x\(Int(extent.height)); it is \(Int(actual.width))x\(Int(actual.height))")
        }
        return [:]
    }

    /// Closes every window but one: the app's first, or its frontmost.
    func single(_ command: [String: Any]) throws -> [String: Any] {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let all = value as? [AXUIElement], !all.isEmpty else { throw Failure("the app exposes no windows") }
        let kept = command["keep"] as? String == "first" ? all.last! : all.first!
        for window in all where !CFEqual(window, kept) {
            var button: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &button) == .success, let button {
                AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
            }
        }
        AXUIElementPerformAction(kept, kAXRaiseAction as CFString)
        usleep(700_000)
        let left = windows().filter { $0.owner == pid && $0.layer == 0 && $0.frame.width > 300 }.count
        guard left == 1 else { throw Failure("\(left) windows are open and one was expected") }
        return ["closed": all.count - 1]
    }

    /// One discrete action: a chord, a click or opening a path.
    func act(_ command: [String: Any]) throws -> [String: Any] {
        let watcher = try live(), frame = try checkedWindow()
        // A change can only be credited to this input if the screen was still.
        _ = try settle(watcher, after: nowNs() - 1, quietMs: 250, timeoutMs: 30_000)
        let minArea = (command["min_area"] as? Double ?? 0.01) * frame.width * frame.height
        let timeout = command["timeout_ms"] as? Double ?? 10_000
        var textArea: CGRect?
        if let part = command["text_area"] as? [Double], part.count == 4 {
            textArea = CGRect(x: frame.minX + part[0] * frame.width, y: frame.minY + part[1] * frame.height,
                              width: (part[2] - part[0]) * frame.width, height: (part[3] - part[1]) * frame.height)
        }
        watcher.watchText(in: textArea)
        defer { watcher.watchText(in: nil) }
        let start: UInt64
        if let chord = command["key"] as? String {
            start = try press(chord)
        } else if let text = command["text"] as? String {
            start = nowNs()
            for letter in text {
                try press(String(letter))
                usleep(15_000)
            }
        } else if let path = command["open"] as? String {
            start = nowNs()
            guard let app = NSRunningApplication(processIdentifier: pid)?.bundleURL else { throw Failure("the app exited") }
            NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            let at = try point(command["click"], in: frame)
            mouse(.mouseMoved, at)
            usleep(UInt32((command["rest_ms"] as? Double ?? 50) * 1_000))
            start = nowNs()
            let right = command["right"] as? Bool == true
            mouse(right ? .rightMouseDown : .leftMouseDown, at)
            let hold = command["hold_ms"] as? Double ?? 40, drift = command["drift"] as? Double ?? 0
            if right {
                usleep(UInt32(hold * 1_000))
                mouse(.rightMouseUp, at)
            } else if drift > 0 {  // A hand moves a little while it presses.
                usleep(UInt32(hold * 500))
                mouse(.leftMouseDragged, CGPoint(x: at.x + drift, y: at.y))
                usleep(UInt32(hold * 500))
                mouse(.leftMouseUp, CGPoint(x: at.x + drift, y: at.y))
            } else {
                usleep(UInt32(hold * 1_000))
                mouse(.leftMouseUp, at)
            }
            if command["double"] as? Bool == true {
                usleep(80_000)
                mouse(.leftMouseDown, at, clicks: 2)
                usleep(40_000)
                mouse(.leftMouseUp, at, clicks: 2)
            }
        }
        if command["measure"] as? Bool == false {
            usleep(200_000)
            _ = try settle(watcher, after: start, quietMs: 250, timeoutMs: max(timeout, 30_000))
            return [:]
        }
        guard let first = try firstLargeChange(watcher, since: start, minArea: minArea, timeoutMs: timeout) else {
            throw Failure("the input changed nothing on screen in \(Int(timeout)) ms")
        }
        // A reply that is still arriving never settles.
        if command["settle"] as? Bool == false { return ["first_ms": ms(start, first.ns), "pressed_ns": start] }
        // The tab strip can change and go still well before the text arrives,
        // so the text is waited for first.
        var filled: Change?
        let deadline = Date(timeIntervalSinceNow: timeout / 1_000)
        while textArea != nil, filled == nil {
            filled = watcher.contentChanges(since: start).first { ($0.text ?? 0) > 300 }
            if filled == nil, Date() > deadline {
                let most = watcher.contentChanges(since: start).compactMap(\.text).max() ?? 0
                throw Failure("no new text appeared in the editor area in \(Int(timeout)) ms (most changed at once: \(most))")
            }
            usleep(5_000)
        }
        let settled = try settle(watcher, after: filled?.ns ?? start, quietMs: command["quiet_ms"] as? Double ?? 400, timeoutMs: max(timeout, 30_000))
        _ = try checkedWindow()
        var shown: [String: Any] = ["first_ms": ms(start, first.ns), "settle_ms": ms(start, settled), "pressed_ns": start]
        if let filled { shown["text_ms"] = ms(start, filled.ns) }
        return shown
    }

    /// Presses a key that opens a file, then clicks after its first line and
    /// types a letter as soon as text shows, as an impatient person would.
    func ready(_ command: [String: Any]) throws -> [String: Any] {
        let watcher = try live(), frame = try checkedWindow()
        guard let part = command["text_area"] as? [Double], part.count == 4, let first = command["first_line"] as? String else {
            throw Failure("needs text_area and first_line")
        }
        let at = try point(command["at"], in: frame), timeout = command["timeout_ms"] as? Double ?? 30_000
        watcher.watchText(in: CGRect(x: frame.minX + part[0] * frame.width, y: frame.minY + part[1] * frame.height,
                                     width: (part[2] - part[0]) * frame.width, height: (part[3] - part[1]) * frame.height))
        defer { watcher.watchText(in: nil) }
        let start = try press(command["key"] as? String ?? "return")
        let deadline = start + UInt64(timeout * 1_000_000)
        var filled: Change?
        while filled == nil {
            guard nowNs() < deadline else { throw Failure("no text appeared in the editor area") }
            usleep(5_000)
            filled = watcher.contentChanges(since: start).first { ($0.text ?? 0) > 300 }
        }
        mouse(.mouseMoved, at)
        mouse(.leftMouseDown, at)
        usleep(40_000)
        mouse(.leftMouseUp, at)
        let pressed = try press("z")
        while (try textAt(command)["text"] as? String)?.hasPrefix(first + "z") != true {
            guard nowNs() < deadline else { throw Failure("the letter never reached the end of the first line") }
            usleep(5_000)
        }
        return ["text_ms": ms(start, filled!.ns), "letter_ms": ms(start, nowNs()), "letter_wait_ms": ms(pressed, nowNs())]
    }

    /// Presses keys one at a time and waits for each to show on the caret's row.
    func type(_ command: [String: Any]) throws -> [String: Any] {
        let watcher = try live(), frame = try checkedWindow()
        guard let keys = command["keys"] as? [String], !keys.isEmpty else { throw Failure("nothing to type") }
        let at = try point(command["at"], in: frame)
        // The line has to grow or shrink by a letter. Any change at all is not
        // enough: an app may repaint the line again, late, for the key before.
        let line = CGRect(x: frame.minX, y: at.y - 5, width: at.x + frame.width * 0.27 - frame.minX, height: 10)
        guard var end = watcher.watchLine(in: line) else { throw Failure("no frame to read the line from") }
        defer { _ = watcher.watchLine(in: nil) }
        var samples: [Double] = [], early = 0
        for (index, key) in keys.enumerated() {
            let start = try press(key), deadline = start + 15_000_000_000
            var from = start, shown: Change?
            while shown == nil {
                guard nowNs() < deadline, let next = try watcher.firstChange(after: from, in: line, timeoutMs: ms(nowNs(), deadline)) else {
                    throw Failure("key \(index + 1) of \(keys.count) never appeared on screen")
                }
                from = next.ns
                if let now = next.lineEnd, key == "delete" ? now <= end - 4 : now >= end + 4 { (shown, end) = (next, now) } else { early += 1 }
            }
            let change = shown!
            samples.append(ms(start, change.ns))
            // Uneven spacing, so presses do not lock to one phase of the refresh.
            sleepUntil(max(change.ns, start) + 60_000_000 + UInt64.random(in: 0..<17_000_000))
        }
        _ = try checkedWindow()
        return ["samples_ms": samples, "other_repaints": early]
    }

    /// Scrolls, or drags the window corner, at a steady speed and records when
    /// each new frame was shown.
    func motion(_ command: [String: Any]) throws -> [String: Any] {
        let watcher = try live(), frame = try checkedWindow()
        let durationMs = command["duration_ms"] as? Double ?? 3_000
        let resizing = command["resize"] as? Bool ?? false
        let speed = command["points_per_s"] as? Double ?? 2_400
        let at = resizing ? CGPoint(x: frame.maxX - 2, y: frame.maxY - 2) : try point(command["at"], in: frame)
        mouse(.mouseMoved, at)
        usleep(150_000)
        // While a reply is still arriving the screen never holds still.
        let moving = command["moving"] as? Bool ?? false
        if !moving { _ = try settle(watcher, after: nowNs() - 1, quietMs: 250, timeoutMs: 30_000) }
        if resizing { mouse(.leftMouseDown, at) }
        // Twice the refresh rate, so every refresh has new input to show.
        let step: UInt64 = 1_000_000_000 / 120
        let start = nowNs(), end = start + UInt64(durationMs * 1_000_000)
        // Scrolling can turn back every `swing` points, for a view with less content.
        let swing = command["swing"] as? Double ?? .infinity
        var tick: UInt64 = 0, sizes: [(ns: UInt64, width: CGFloat)] = [(start, frame.width)]
        while start + tick * step < end {
            sleepUntil(start + tick * step)
            let elapsed = Double(tick * step) / 1e9
            if resizing {
                // Triangle wave up to 300 points narrower and back.
                let phase = (elapsed * speed / 300).truncatingRemainder(dividingBy: 2)
                let inset = 300 * (phase < 1 ? phase : 2 - phase)
                mouse(.leftMouseDragged, CGPoint(x: at.x - inset, y: at.y - inset / 2))
                // Pixels are no proof here: macOS repaints around a window its
                // app is too busy to resize. The size itself is.
                let width = windows().first { $0.owner == pid && $0.layer == 0 }?.frame.width ?? 0
                if width != sizes.last!.width { sizes.append((nowNs(), width)) }
            } else {
                let forward = Int(elapsed * abs(speed) / swing) % 2 == 0
                let event = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 1,
                                    wheel1: Int32((forward ? -speed : speed) / 120), wheel2: 0, wheel3: 0)
                event?.location = at
                event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event?.post(tap: .cghidEventTap)
            }
            tick += 1
        }
        if resizing {
            mouse(.leftMouseDragged, at)
            mouse(.leftMouseUp, at)
            guard sizes.map(\.width).min()! < frame.width - 100 else { throw Failure("dragging the corner did not resize the window") }
        }
        let shown = resizing ? sizes.dropFirst().map(\.ns) : watcher.contentChanges(since: start).map(\.ns).filter { $0 <= end }
        guard shown.count >= 5 else { throw Failure("only \(shown.count) frames changed during \(Int(durationMs)) ms of input") }
        let asked = nowNs()
        if !moving { _ = try settle(watcher, after: end, quietMs: 400, timeoutMs: 30_000) }
        if !resizing, !moving, ms(shown.last!, end) > 500, ms(asked, nowNs()) < 600 {
            throw Failure("the view stopped while the app was responsive, so it ran out of content to scroll")
        }
        _ = try checkedWindow()
        // Ending at `end` keeps a freeze that never recovers in the record.
        let gaps = zip(shown, shown.dropFirst() + [max(end, shown.last!)]).map { ms($0, $1) }
        return ["first_ms": ms(start, shown[0]), "gaps_ms": gaps, "duration_ms": ms(shown[0], end)]
    }

    /// Paint gaps while the app works on its own, and how long its main thread
    /// takes to answer a trivial request meanwhile. The second needs nothing
    /// built into the app, so it also covers builds without a recorder.
    func watch(_ command: [String: Any]) throws -> [String: Any] {
        let watcher = try live()
        _ = try checkedWindow()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 30)
        let start = nowNs(), end = start + UInt64((command["duration_ms"] as? Double ?? 5_000) * 1_000_000)
        var answers: [Double] = []
        while nowNs() < end {
            let asked = nowNs()
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) != .cannotComplete else {
                throw Failure("the app did not respond for \(Int(ms(asked, nowNs()))) ms")
            }
            answers.append(ms(asked, nowNs()))
            sleepUntil(min(asked + 50_000_000, end))
        }
        _ = try checkedWindow()
        let shown = watcher.contentChanges(since: start).map(\.ns).filter { $0 <= end }
        // A reader away from the end should see nothing move, so few frames can be right.
        guard shown.count >= 5 || command["may_be_still"] as? Bool == true else { throw Failure("only \(shown.count) frames changed while the app was watched") }
        // Both ends count, so a freeze at either one stays in the record.
        let times = [start] + shown + [end]
        return ["gaps_ms": zip(times, times.dropFirst()).map { ms($0, $1) }, "duration_ms": ms(start, end), "answer_ms": answers]
    }

    private func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func readFrame(_ element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let at = read(element, kAXPositionAttribute), let extent = read(element, kAXSizeAttribute),
              AXValueGetValue(at as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func readRange(_ element: AXUIElement, _ name: String) -> CFRange? {
        var range = CFRange()
        guard let value = read(element, name), AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    /// The text view a click at `at` would land in, or nil when the app does not say.
    private func textView(at command: [String: Any]) throws -> AXUIElement? {
        let at = try point(command["at"], in: checkedWindow())
        var element: AXUIElement?
        AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(at.x), Float(at.y), &element)
        while let one = element, !(read(one, kAXNumberOfCharactersAttribute) is Int) {
            element = read(one, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        return element
    }

    /// The start of that view's text, and its label.
    func textAt(_ command: [String: Any]) throws -> [String: Any] {
        guard let view = try textView(at: command), let length = read(view, kAXNumberOfCharactersAttribute) as? Int else { return [:] }
        var range = CFRange(location: 0, length: min(length, command["count"] as? Int ?? 200)), text: CFTypeRef?
        AXUIElementCopyParameterizedAttributeValue(view, kAXStringForRangeParameterizedAttribute as CFString, AXValueCreate(.cfRange, &range)!, &text)
        return ["text": text as? String ?? "", "label": read(view, kAXDescriptionAttribute) as? String ?? ""]
    }

    /// The fonts the app says the view's first characters are drawn in.
    func fonts(_ command: [String: Any]) throws -> [String: Any] {
        guard let view = try textView(at: command), let length = read(view, kAXNumberOfCharactersAttribute) as? Int else { throw Failure("no text there") }
        var range = CFRange(location: 0, length: min(length, 2_000)), value: CFTypeRef?
        AXUIElementCopyParameterizedAttributeValue(view, kAXAttributedStringForRangeParameterizedAttribute as CFString, AXValueCreate(.cfRange, &range)!, &value)
        guard let text = value as? NSAttributedString else { throw Failure("the app does not say which font it uses") }
        var found: [String: Int] = [:]
        text.enumerateAttribute(NSAttributedString.Key("AXFont"), in: NSRange(location: 0, length: text.length)) { value, part, _ in
            let font = value as? [String: Any]
            found["\(font?["AXFontName"] as? String ?? "not given") \(font?["AXFontSize"] as? Double ?? 0)", default: 0] += part.length
        }
        return ["fonts": found]
    }

    private func scroller(of view: AXUIElement) -> (area: AXUIElement, bar: AXUIElement)? {
        var element: AXUIElement? = view
        while let one = element {
            if let bar = read(one, kAXVerticalScrollBarAttribute) { return (one, bar as! AXUIElement) }
            element = read(one, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        return nil
    }

    /// Which characters of the text are on screen, and where the scroll bar is.
    func view(_ command: [String: Any]) throws -> [String: Any] {
        guard let view = try textView(at: command), let shown = readRange(view, kAXVisibleCharacterRangeAttribute),
              let length = read(view, kAXNumberOfCharactersAttribute) as? Int, let scroller = scroller(of: view),
              let area = readFrame(scroller.area) else { throw Failure("the app does not say which text is on screen") }
        let window = try checkedWindow()
        return ["first": shown.location, "last": shown.location + shown.length, "length": length,
                "caret": readRange(view, kAXSelectedTextRangeAttribute)?.location ?? -1,
                "bar": read(scroller.bar, kAXValueAttribute) as? Double ?? -1,
                "left": (area.minX - window.minX) / window.width, "top": (area.minY - window.minY) / window.height,
                "right": (area.maxX - window.minX) / window.width, "bottom": (area.maxY - window.minY) / window.height]
    }

    /// Drags the scroll bar's knob to `to`, from 0 at the top to 1 at the end,
    /// then watches the text for `watch_ms`. Needs bars that are always shown.
    func dragBar(_ command: [String: Any]) throws -> [String: Any] {
        let watcher = try live()
        guard let view = try textView(at: command), let scroller = scroller(of: view), let track = readFrame(scroller.bar),
              let knob = (read(scroller.bar, kAXChildrenAttribute) as? [AXUIElement])?
                  .first(where: { read($0, kAXRoleAttribute) as? String == kAXValueIndicatorRole }).flatMap(readFrame),
              track.width > 5, let area = readFrame(scroller.area) else { throw Failure("no scroll bar knob to drag") }
        let to = command["to"] as? Double ?? 1
        let from = CGPoint(x: knob.midX, y: knob.midY)
        // Past the end when asked for the end, as a person would drag.
        let target = to >= 1 ? track.maxY + 40 : track.minY + knob.height / 2 + to * (track.height - knob.height)
        watcher.watchText(in: area.insetBy(dx: area.width * 0.2, dy: area.height * 0.15))
        defer { watcher.watchText(in: nil) }
        mouse(.mouseMoved, from)
        usleep(50_000)
        let start = nowNs()
        mouse(.leftMouseDown, from)
        let steps = 48
        for step in 1...steps {
            sleepUntil(start + UInt64(step) * 1_000_000_000 / 120)
            mouse(.leftMouseDragged, CGPoint(x: from.x, y: from.y + (target - from.y) * Double(step) / Double(steps)))
        }
        mouse(.leftMouseUp, CGPoint(x: from.x, y: target))
        let released = nowNs(), end = released + UInt64((command["watch_ms"] as? Double ?? 3_000) * 1_000_000)
        sleepUntil(end)
        _ = try checkedWindow()
        // Only frames that repainted a good part of the text say whether it was blank.
        let shown = watcher.contentChanges(since: start).filter { $0.ns <= end && $0.text != nil }
        guard !shown.isEmpty else { throw Failure("dragging the scroll bar changed no text") }
        var blank = 0.0
        for (index, change) in shown.enumerated() where change.text! < 300 {
            blank += ms(change.ns, index + 1 < shown.count ? shown[index + 1].ns : end)
        }
        return ["first_ms": ms(start, shown[0].ns), "blank_ms": blank, "last_repaint_ms": max(0, ms(released, shown.last!.ns)),
                "repaints_after": shown.filter { ms(released, $0.ns) > 100 }.count]
    }

    /// Every element whose spoken label starts with `prefix`, in the order
    /// accessibility gives them, with the scroll area each one is in. With
    /// `label` and `action`, performs that action on the first exact match.
    func labelled(_ command: [String: Any]) throws -> [String: Any] {
        let prefix = command["prefix"] as? String ?? "", window = try checkedWindow()
        let box = { (frame: CGRect?) -> [Double] in  // Empty for a frame without real numbers: JSON has no infinity, and the driver would end on it.
            frame.flatMap { [$0.minX, $0.minY, $0.maxX, $0.maxY].allSatisfy(\.isFinite) ? $0 : nil }.map { [($0.minX - window.minX) / window.width, ($0.minY - window.minY) / window.height,
                         ($0.maxX - window.minX) / window.width, ($0.maxY - window.minY) / window.height] } ?? []
        }
        var found: [(element: AXUIElement, entry: [String: Any])] = [], visited = 0
        func walk(_ element: AXUIElement, _ area: CGRect?) {
            visited += 1
            guard visited <= 20_000 else { return }
            let role = read(element, kAXRoleAttribute) as? String ?? ""
            let area = role == kAXScrollAreaRole ? readFrame(element) : area
            let label = [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute]
                .lazy.compactMap { self.read(element, $0) as? String }.first { !$0.isEmpty } ?? ""
            if label.hasPrefix(prefix) {
                var names: CFArray?
                AXUIElementCopyActionNames(element, &names)
                found.append((element, ["label": label, "role": role, "box": box(readFrame(element)), "area": box(area),
                                        "actions": names as? [String] ?? [], "value": read(element, kAXValueAttribute) as? String ?? "",
                                        "children": (read(element, kAXChildrenAttribute) as? [AXUIElement])?.count ?? 0]))
            }
            for child in read(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(child, area) }
        }
        guard let main = read(AXUIElementCreateApplication(pid), kAXMainWindowAttribute) else { throw Failure("the app exposes no main window") }
        if command["dialog"] as? Bool == true {  // A question, wherever it is: a window of its own, or on any window.
            for one in read(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? [] {
                if read(one, kAXModalAttribute) as? Bool == true || read(one, kAXSubroleAttribute) as? String == kAXDialogSubrole { walk(one, nil) }
                for sheet in read(one, kAXChildrenAttribute) as? [AXUIElement] ?? [] where read(sheet, kAXRoleAttribute) as? String == kAXSheetRole { walk(sheet, nil) }
            }
        } else if command["sheet"] as? Bool == true {
            let sheets = (read(main as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []).filter { read($0, kAXRoleAttribute) as? String == kAXSheetRole }
            for sheet in sheets { walk(sheet, nil) }
        } else {
            walk(main as! AXUIElement, nil)
        }
        guard visited <= 20_000 else { throw Failure("the accessibility tree is too large to read whole") }
        var reply: [String: Any] = ["found": found.map(\.entry)]
        if let action = command["action"] as? String {
            guard let target = found.first(where: { $0.entry["label"] as? String == command["label"] as? String }) else {
                throw Failure("nothing is labelled \(command["label"] ?? "")")
            }
            // A custom action's system name holds more than its spoken name.
            guard let name = (target.entry["actions"] as? [String])?.first(where: { $0 == action || $0.contains("Name:\(action)\n") }) else {
                throw Failure("\(command["label"] ?? "") offers no \(action) action")
            }
            reply["result"] = Int(AXUIElementPerformAction(target.element, name as CFString).rawValue)
            usleep(700_000)
        }
        return reply
    }

    /// Where typed keys go: the focused element's role, label and identifier.
    func focus() -> [String: Any] {
        guard let focused = read(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else { return ["role": "nothing"] }
        let element = focused as! AXUIElement
        return ["role": read(element, kAXRoleAttribute) as? String ?? "", "label": read(element, kAXDescriptionAttribute) as? String ?? "",
                "id": read(element, kAXIdentifierAttribute) as? String ?? "", "text": String((read(element, kAXValueAttribute) as? String ?? "").prefix(80))]
    }

    func hover(_ command: [String: Any]) throws -> [String: Any] {
        mouse(.mouseMoved, try point(command["at"], in: checkedWindow()))
        usleep(500_000)
        _ = try live().settle(after: nowNs() - 1, quietMs: 400, timeoutMs: 15_000)
        return [:]
    }

    /// The main window's title and document, to show which file is in front.
    func title() -> [String: Any] {
        var window: CFTypeRef?, found: [String: Any] = [:]
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXMainWindowAttribute as CFString, &window)
        guard let window else { return [:] }
        for (key, name) in [("title", kAXTitleAttribute), ("document", kAXDocumentAttribute)] {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(window as! AXUIElement, name as CFString, &value)
            found[key] = value as? String
        }
        return found
    }

    /// Where the focused text view says its caret is, or nothing if it does not say.
    func caret() -> [String: Any] {
        func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        guard let focused = read(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute),
              let range = read(focused as! AXUIElement, kAXSelectedTextRangeAttribute) else { return [:] }
        var bounds: CFTypeRef?, box = CGRect.zero
        guard AXUIElementCopyParameterizedAttributeValue(
                focused as! AXUIElement, kAXBoundsForRangeParameterizedAttribute as CFString, range, &bounds) == .success,
              let bounds, AXValueGetValue(bounds as! AXValue, .cgRect, &box), box.height > 0 else { return [:] }
        return ["caret_y": box.midY]
    }

    /// Saves part of the front window and counts the points that differ from an
    /// approved picture of the same part.
    func matches(_ command: [String: Any]) throws -> [String: Any] {
        _ = try checkedWindow()
        guard let front = windows().first(where: { $0.owner == pid && $0.layer == 0 && $0.frame.width > 400 })?.frame,
              let part = command["area"] as? [Double], part.count == 4, let save = command["save"] as? String else { throw Failure("needs a window, an area and save") }
        // In points, so that the size of the window does not matter.
        let now = try live().gray(in: CGRect(x: front.minX + part[0], y: front.minY + part[1], width: part[2] - part[0], height: part[3] - part[1]))
        guard let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: now.width, pixelsHigh: now.height, bitsPerSample: 8, samplesPerPixel: 1,
                                           hasAlpha: false, isPlanar: false, colorSpaceName: .deviceWhite, bytesPerRow: now.width, bitsPerPixel: 8) else {
            throw Failure("no picture")
        }
        for (index, byte) in now.bytes.enumerated() { image.bitmapData![index] = byte }
        try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: save))
        // One count for each approved picture.
        let counts = try (command["approved"] as? [String] ?? []).map { path in
            guard let data = FileManager.default.contents(atPath: path), let old = NSBitmapImageRep(data: data),
                  old.pixelsWide == now.width, old.pixelsHigh == now.height, old.bitsPerPixel == 8, let bytes = old.bitmapData else {
                throw Failure("the approved picture \(path) is missing or has another size or format")
            }
            var differing = 0
            for y in 0..<now.height { for x in 0..<now.width where abs(Int(bytes[y * old.bytesPerRow + x]) - Int(now.bytes[y * now.width + x])) > 40 { differing += 1 } }
            return differing
        }
        return ["differing": counts]
    }

    /// How many windows the app has, and how many are dialogs waiting for an answer.
    func dialogs() throws -> [String: Any] {
        guard let all = read(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement], !all.isEmpty else { throw Failure("the app exposes no windows") }
        return ["windows": all.count, "dialogs": all.filter { read($0, kAXModalAttribute) as? Bool == true || read($0, kAXSubroleAttribute) as? String == kAXDialogSubrole }.count]
    }

    /// The menu items that Command and a letter stand for, and whether each is on.
    func shortcut(_ command: [String: Any]) -> [String: Any] {
        var items: [String] = []
        func walk(_ element: AXUIElement, _ depth: Int) {
            if read(element, kAXMenuItemCmdCharAttribute) as? String == command["letter"] as? String,
               (read(element, kAXMenuItemCmdModifiersAttribute) as? Int ?? -1) == 0 {
                items.append("\(read(element, kAXTitleAttribute) as? String ?? "?") (\(read(element, kAXEnabledAttribute) as? Bool == true ? "on" : "off"))")
            }
            if depth < 4 { for child in read(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(child, depth + 1) } }
        }
        if let bar = read(AXUIElementCreateApplication(pid), kAXMenuBarAttribute) { walk(bar as! AXUIElement, 0) }
        return ["items": items]
    }

    /// Chooses a menu item by its title, wherever it is in the menu bar.
    func menu(_ command: [String: Any]) throws -> [String: Any] {
        let title = command["title"] as? String ?? ""
        func find(_ element: AXUIElement, _ depth: Int) -> AXUIElement? {
            if read(element, kAXRoleAttribute) as? String == kAXMenuItemRole, (read(element, kAXTitleAttribute) as? String)?.hasPrefix(title) == true { return element }
            guard depth < 6 else { return nil }
            for child in read(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let found = find(child, depth + 1) { return found } }
            return nil
        }
        guard let bar = read(AXUIElementCreateApplication(pid), kAXMenuBarAttribute), let item = find(bar as! AXUIElement, 0) else { throw Failure("no menu item is called \(title)") }
        guard read(item, kAXEnabledAttribute) as? Bool == true else { throw Failure("the menu item \(title) is off") }
        AXUIElementPerformAction(item, kAXPressAction as CFString)
        usleep(500_000)
        return [:]
    }

    /// Every menu as text. Each is opened first: an app decides what is dim then.
    func menus() throws -> [String: Any] {
        guard let bar = read(AXUIElementCreateApplication(pid), kAXMenuBarAttribute) else { throw Failure("the app has no menu bar") }
        var lines: [String] = []
        func walk(_ menu: AXUIElement, _ depth: Int) {
            for item in read(menu, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                let title = read(item, kAXTitleAttribute) as? String ?? "", key = read(item, kAXMenuItemCmdCharAttribute) as? String ?? ""
                let code = read(item, kAXMenuItemCmdVirtualKeyAttribute) as? Int, held = read(item, kAXMenuItemCmdModifiersAttribute) as? Int ?? 0
                var line = String(repeating: "    ", count: depth) + (title.isEmpty ? "--" : title)
                if !key.isEmpty || code != nil {
                    line += "  [" + (held & 4 != 0 ? "Control-" : "") + (held & 2 != 0 ? "Option-" : "") + (held & 1 != 0 ? "Shift-" : "") + (held & 8 == 0 ? "Command-" : "")
                        + (key.isEmpty || key.unicodeScalars.allSatisfy { $0.value < 33 || $0.value > 0xF6FF } ? "key code \(code ?? -1)" : key) + "]"
                }
                if !title.isEmpty, read(item, kAXEnabledAttribute) as? Bool != true { line += "  (dim)" }
                if let mark = read(item, kAXMenuItemMarkCharAttribute) as? String, !mark.isEmpty { line += "  (\(mark))" }
                lines.append(line)
                if depth < 4 { for inner in read(item, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(inner, depth + 1) } }
            }
        }
        for top in (read(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []).dropFirst() {  // The first is Apple's own.
            lines.append("\n# " + (read(top, kAXTitleAttribute) as? String ?? ""))
            AXUIElementPerformAction(top, kAXPressAction as CFString)
            usleep(500_000)
            for menu in read(top, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                walk(menu, 0)
                AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            }
            usleep(300_000)
        }
        return ["text": lines.joined(separator: "\n")]
    }

    /// Moves the pointer back and forth over the editor at 120 moves a second,
    /// as a hand does. The reply says what that cost the app.
    func sweep(_ command: [String: Any]) throws -> [String: Any] {
        let frame = try checkedWindow(), from = try point(command["from"], in: frame), to = try point(command["to"], in: frame)
        mouse(.mouseMoved, from)
        usleep(700_000)
        let moves = command["moves"] as? Int ?? 480, before = try usage(pid), start = nowNs()
        for move in 1...moves {
            let along = Double(move % 240) / 120, part = along <= 1 ? along : 2 - along
            mouse(.mouseMoved, CGPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part))
            let due = start + UInt64(move) * 8_333_333
            if nowNs() < due { usleep(UInt32((due - nowNs()) / 1_000)) }
        }
        let after = try usage(pid)
        return ["cpu_s": (after["cpu_s"] as? Double ?? 0) - (before["cpu_s"] as? Double ?? 0), "seconds": ms(start, nowNs()) / 1_000, "moves": moves]
    }

    /// Brings another of the app's windows to the front, by its place in the
    /// app's own list, which runs from front to back.
    func raise(_ command: [String: Any]) throws -> [String: Any] {
        guard let all = read(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement],
              let index = command["index"] as? Int, all.indices.contains(index) else { throw Failure("there is no such window") }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(all[index], kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(all[index], kAXMainAttribute as CFString, kCFBooleanTrue)
        usleep(700_000)
        return [:]
    }

    /// Ends the app as a crash would: no warning, and nothing else is told.
    /// What it had started is ended a second later, so the next run is clean.
    func crash() throws -> [String: Any] {
        guard pid > 0 else { throw Failure("no app launched") }
        watcher?.stop()
        watcher = nil
        let tree = processTree(pid), app = pid
        kill(app, SIGKILL)
        let deadline = nowNs() + 5_000_000_000
        while kill(app, 0) == 0, nowNs() < deadline { usleep(20_000) }
        guard kill(app, 0) != 0 else { throw Failure("the app outlived SIGKILL") }
        usleep(1_000_000)
        for one in tree where one != app { kill(one, SIGKILL) }
        pid = 0
        return [:]
    }

    func still(_ command: [String: Any]) throws -> [String: Any] {
        _ = try live().settle(after: nowNs() - 1, quietMs: command["quiet_ms"] as? Double ?? 1_000,
                              timeoutMs: command["timeout_ms"] as? Double ?? 30_000)
        return [:]
    }

    /// Presses keys one after another without waiting for the app, `gap_ms`
    /// apart, and says how long after the first one the last went down.
    func keys(_ command: [String: Any]) throws -> [String: Any] {
        _ = try checkedWindow()
        let chords = command["keys"] as? [String] ?? [], gap = command["gap_ms"] as? Double ?? 100
        var pressed: [UInt64] = []
        for (number, chord) in chords.enumerated() {
            if number > 0 { usleep(UInt32(gap * 1_000)) }
            pressed.append(try press(chord))
        }
        return ["between_ms": ms(pressed.first ?? 0, pressed.last ?? 0)]
    }

    /// Drives an app that something else started.
    func adopt(_ command: [String: Any]) throws -> [String: Any] {
        guard let path = command["app"] as? String, let executable = Bundle(path: path)?.executableURL?.resolvingSymlinksInPath(),
              let app = NSWorkspace.shared.runningApplications.first(where: { $0.executableURL?.resolvingSymlinksInPath() == executable }) else { throw Failure("the app is not running") }
        let watcher = ScreenWatcher()
        try watcher.start()
        (self.watcher, pid) = (watcher, app.processIdentifier)
        app.activate()
        usleep(1_000_000)
        return ["pid": pid]
    }

    /// Drags what is at `from` to `to` in about a second, as a hand does.
    func drag(_ command: [String: Any]) throws -> [String: Any] {
        let frame = try checkedWindow(), from = try point(command["from"], in: frame), to = try point(command["to"], in: frame)
        mouse(.mouseMoved, from)
        usleep(500_000)
        mouse(.leftMouseDown, from)
        usleep(UInt32((command["hold_ms"] as? Double ?? 150) * 1_000))
        let steps = command["steps"] as? Int ?? 60
        for step in 1...steps {
            let part = Double(step) / Double(steps)
            mouse(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part))
            usleep(14_000)
        }
        usleep(400_000)
        mouse(.leftMouseUp, to)
        usleep(1_200_000)  // An item dropped nowhere flies back first.
        let after = try checkedWindow()
        return ["window_moved": [after.minX - frame.minX, after.minY - frame.minY]]
    }

    func quit() -> [String: Any] {
        watcher?.stop()
        watcher = nil
        guard pid > 0 else { return [:] }
        let tree = processTree(pid)
        // Ask first: a killed app may greet the next launch with crash recovery.
        NSRunningApplication(processIdentifier: pid)?.terminate()
        for (wait, signal) in [(8.0, SIGKILL), (5.0, 0)] {
            let deadline = nowNs() + UInt64(wait * 1e9)
            while kill(pid, 0) == 0, nowNs() < deadline { usleep(20_000) }
            if signal != 0 { for one in tree { kill(one, signal) } }
        }
        pid = 0
        return [:]
    }

    func run(_ command: [String: Any]) throws -> [String: Any] {
        switch command["do"] as? String {
        case "host": return hostState()
        case "launch": return try launch(command)
        case "adopt": return try adopt(command)
        case "keys": return try keys(command)
        case "frame": return try frame(command)
        case "single": return try single(command)
        case "act": return try act(command)
        case "type": return try type(command)
        case "motion": return try motion(command)
        case "caret": return caret()
        case "title": return title()
        case "watch": return try watch(command)
        case "ready": return try ready(command)
        case "text_at": return try textAt(command)
        case "view": return try view(command)
        case "fonts": return try fonts(command)
        case "drag_bar": return try dragBar(command)
        case "hover": return try hover(command)
        case "focus": return focus()
        case "labelled": return try labelled(command)
        case "record": try live().record(to: command["path"] as? String); return [:]
        case "sharp": try live().saveSharp(command["path"] as? String ?? ""); return [:]
        case "hues":
            let frame = try checkedWindow()
            return ["hues": try live().hues(in: CGRect(x: frame.minX + frame.width * 0.3, y: frame.minY + frame.height * 0.2,
                                                       width: frame.width * 0.35, height: frame.height * 0.4))]
        case "edges":
            let frame = try checkedWindow()
            guard let part = command["area"] as? [Double], part.count == 4 else { throw Failure("needs an area") }
            return ["edges": try live().edges(in: CGRect(x: frame.minX + part[0] * frame.width, y: frame.minY + part[1] * frame.height,
                                                         width: (part[2] - part[0]) * frame.width, height: (part[3] - part[1]) * frame.height))]
        case "matches": return try matches(command)
        case "still": return try still(command)
        case "dialogs": return try dialogs()
        case "usage": return try usage(pid)
        case "png": try live().savePNG(command["path"] as? String ?? ""); return [:]
        case "raise": return try raise(command)
        case "crash": return try crash()
        case "shortcut": return shortcut(command)
        case "menu": return try menu(command)
        case "menus": return try menus()
        case "sweep": return try sweep(command)
        case "drag": return try drag(command)
        case "alive": return ["alive": pid > 0 && kill(pid, 0) == 0]
        case "quit": return quit()
        default: throw Failure("unknown command")
        }
    }
}

// MARK: - Calibration app

final class TargetView: NSView {
    private let stallMs = Double(ProcessInfo.processInfo.environment["PERF_TARGET_STALL_MS"] ?? "") ?? 0
    /// Recolours the typed text this long after each key, as an editor that
    /// highlights late does. It must not count as the next key being shown.
    private let lateMs = Double(ProcessInfo.processInfo.environment["PERF_TARGET_LATE_MS"] ?? "") ?? 0
    private var recoloured = false
    private var typed = "", offset = 0.0, lastHalfSecond: UInt64 = 0
    /// Moves the lines 60 times a second, with the same known stalls, the way
    /// an arriving reply does. No input is involved.
    func playStream() {
        // Later than a launch takes to settle, since this never does.
        let timer = Timer(fire: Date(timeIntervalSinceNow: 6), interval: 1 / 60, repeats: true) { [weak self] _ in self?.advance(by: 3) }
        RunLoop.main.add(timer, forMode: .common)
    }
    private func advance(by points: Double) {
        let halfSecond = nowNs() / 500_000_000
        if halfSecond != lastHalfSecond { Thread.sleep(forTimeInterval: stallMs / 1_000) }
        lastHalfSecond = halfSecond
        offset += points
        needsDisplay = true
    }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func keyDown(with event: NSEvent) {
        Thread.sleep(forTimeInterval: stallMs / 1_000)
        if event.keyCode == 51 { typed = String(typed.dropLast()) } else { typed += event.characters ?? "" }
        needsDisplay = true
        guard lateMs > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + lateMs / 1_000) { [weak self] in
            self?.recoloured.toggle()
            self?.needsDisplay = true
        }
    }
    /// Two stalls a second by the clock. AppKit merges scroll events, so
    /// counting them would not give a known rate.
    override func scrollWheel(with event: NSEvent) {
        advance(by: event.scrollingDeltaY)
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        NSColor.darkGray.setFill()
        for line in 0..<40 {
            let y = (Double(line) * 24 + offset).truncatingRemainder(dividingBy: 960)
            NSRect(x: 40, y: y < 0 ? y + 960 : y, width: 200 + Double(line % 7) * 40, height: 10).fill()
        }
        (typed as NSString).draw(at: NSPoint(x: 700, y: bounds.height / 2 - 22), withAttributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: recoloured ? NSColor.blue : .black
        ])
    }
}

func runTarget() {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1200, height: 800),
                          styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
    let view = TargetView()
    window.contentView = view
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(view)
    app.activate(ignoringOtherApps: true)
    if ProcessInfo.processInfo.environment["PERF_TARGET_STREAM"] == "1" { view.playStream() }
    app.run()
}

// MARK: - Entry

if ProcessInfo.processInfo.environment["PERF_TARGET"] == "1" {
    runTarget()
} else {
    // ScreenCaptureKit needs a window-server connection a plain tool lacks.
    _ = NSApplication.shared
    NSApplication.shared.setActivationPolicy(.prohibited)
    var assertion: IOPMAssertionID = 0
    IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                IOPMAssertionLevel(kIOPMAssertionLevelOn), "ide-perf measurement" as CFString, &assertion)
    Thread.detachNewThread {
        let session = Session()
        while let line = readLine() {
            var reply: [String: Any]
            do {
                guard let command = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                    throw Failure("not a JSON object")
                }
                reply = try session.run(command)
                reply["ok"] = true
            } catch let failure as Failure {
                reply = ["ok": false, "error": failure.message]
            } catch {
                reply = ["ok": false, "error": error.localizedDescription]
            }
            let data = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{\"ok\":false,\"error\":\"unencodable reply\"}".utf8)
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
        _ = session.quit()
        exit(0)
    }
    NSApplication.shared.run()
}
