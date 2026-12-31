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
    /// A blinking caret is a bar a few points wide. Anything wider is content.
    var isContent: Bool { box.width > 4 }
}

/// Captures every window that belongs to an app started after `start()`.
/// Excluding apps instead of including one means the launch itself, and any
/// helper process that draws a panel, is seen from its first frame.
final class ScreenWatcher: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "perf.frames", qos: .userInteractive)
    private let lock = NSCondition()
    private var changes: [Change] = []
    private var stopped: String?
    private var previous: CVPixelBuffer?
    private(set) var frames = 0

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
        guard let previous, let box = Self.difference(previous, pixels) else { return }
        lock.lock()
        changes.append(Change(ns: ticksToNs(shown), box: box))
        lock.broadcast()
        lock.unlock()
    }

    private static func difference(_ old: CVPixelBuffer, _ new: CVPixelBuffer) -> CGRect? {
        CVPixelBufferLockBaseAddress(old, .readOnly)
        CVPixelBufferLockBaseAddress(new, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(old, .readOnly)
            CVPixelBufferUnlockBaseAddress(new, .readOnly)
        }
        guard let oldBase = CVPixelBufferGetBaseAddress(old), let newBase = CVPixelBufferGetBaseAddress(new) else { return nil }
        let width = CVPixelBufferGetWidth(new), height = CVPixelBufferGetHeight(new)
        let oldStride = CVPixelBufferGetBytesPerRow(old), newStride = CVPixelBufferGetBytesPerRow(new)
        var left = width, right = -1, top = -1, bottom = -1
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
        }
        guard top >= 0 else { return nil }
        return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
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
            let last = contentChanges(since: since).last?.ns ?? since
            if ms(last, nowNs()) >= quietMs { return last }
            if nowNs() > deadline { throw Failure("the window was still changing after \(Int(timeoutMs)) ms") }
            usleep(10_000)
        }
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

func processTree(_ root: pid_t) -> [pid_t] {
    var pids = [pid_t](repeating: 0, count: 8_192)
    let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
    var parents: [pid_t: pid_t] = [:]
    for pid in pids.prefix(max(0, count)) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size { parents[pid] = pid_t(info.pbi_ppid) }
    }
    var tree = [root], index = 0
    while index < tree.count {
        tree += parents.filter { $0.value == tree[index] }.keys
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
        cpu += Double(ticksToNs(one.ri_user_time + one.ri_system_time)) / 1e9
        footprint += Double(one.ri_phys_footprint)
        wakeups += Double(one.ri_pkg_idle_wkups + one.ri_interrupt_wkups)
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
    " ": 49, "`": 50, "delete": 51, "escape": 53, "down": 125, "up": 126
]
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

func mouse(_ type: CGEventType, _ point: CGPoint) {
    pointer = point
    CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
        .post(tap: .cghidEventTap)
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
            if window.frame.intersects(main.frame) { throw Failure("another app's window covers the app") }
        }
        if let pointer, let actual = CGEvent(source: nil)?.location,
           abs(actual.x - pointer.x) > 3 || abs(actual.y - pointer.y) > 3 {
            throw Failure("someone moved the pointer during the run")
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
        return CGPoint(x: frame.minX + at[0] * frame.width, y: frame.minY + at[1] * frame.height)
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

    /// One discrete action: a chord, a click or opening a path.
    func act(_ command: [String: Any]) throws -> [String: Any] {
        let watcher = try live(), frame = try checkedWindow()
        // A change can only be credited to this input if the screen was still.
        _ = try watcher.settle(after: nowNs() - 1, quietMs: 250, timeoutMs: 10_000)
        let minArea = (command["min_area"] as? Double ?? 0.01) * frame.width * frame.height
        let timeout = command["timeout_ms"] as? Double ?? 10_000
        let start: UInt64
        if let chord = command["key"] as? String {
            start = try press(chord)
        } else if let path = command["open"] as? String {
            start = nowNs()
            guard let app = NSRunningApplication(processIdentifier: pid)?.bundleURL else { throw Failure("the app exited") }
            NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            let at = try point(command["click"], in: frame)
            start = nowNs()
            mouse(.leftMouseDown, at)
            mouse(.leftMouseUp, at)
        }
        if command["measure"] as? Bool == false {
            usleep(200_000)
            _ = try watcher.settle(after: start, quietMs: 250, timeoutMs: timeout)
            return [:]
        }
        guard let first = try firstLargeChange(watcher, since: start, minArea: minArea, timeoutMs: timeout) else {
            throw Failure("the input changed nothing on screen in \(Int(timeout)) ms")
        }
        let settled = try watcher.settle(after: start, quietMs: command["quiet_ms"] as? Double ?? 400, timeoutMs: timeout)
        _ = try checkedWindow()
        return ["first_ms": ms(start, first.ns), "settle_ms": ms(start, settled)]
    }

    /// Presses keys one at a time and waits for each to show on the caret's row.
    func type(_ command: [String: Any]) throws -> [String: Any] {
        let watcher = try live(), frame = try checkedWindow()
        guard let keys = command["keys"] as? [String], !keys.isEmpty else { throw Failure("nothing to type") }
        let at = try point(command["at"], in: frame)
        let row = CGRect(x: frame.minX, y: at.y - 14, width: frame.width, height: 28)
        var samples: [Double] = []
        for (index, key) in keys.enumerated() {
            let start = try press(key)
            guard let change = try watcher.firstChange(after: start, in: row, timeoutMs: 3_000) else {
                throw Failure("key \(index + 1) of \(keys.count) never appeared on screen")
            }
            samples.append(ms(start, change.ns))
            // Uneven spacing, so presses do not lock to one phase of the refresh.
            sleepUntil(max(change.ns, start) + 60_000_000 + UInt64.random(in: 0..<17_000_000))
        }
        _ = try checkedWindow()
        return ["samples_ms": samples]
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
        _ = try watcher.settle(after: nowNs() - 1, quietMs: 250, timeoutMs: 10_000)
        if resizing { mouse(.leftMouseDown, at) }
        // Twice the refresh rate, so every refresh has new input to show.
        let step: UInt64 = 1_000_000_000 / 120
        let start = nowNs(), end = start + UInt64(durationMs * 1_000_000)
        var tick: UInt64 = 0, smallest = frame.width
        while start + tick * step < end {
            sleepUntil(start + tick * step)
            let elapsed = Double(tick * step) / 1e9
            if resizing {
                // Triangle wave up to 300 points narrower and back.
                let phase = (elapsed * speed / 300).truncatingRemainder(dividingBy: 2)
                let inset = 300 * (phase < 1 ? phase : 2 - phase)
                mouse(.leftMouseDragged, CGPoint(x: at.x - inset, y: at.y - inset / 2))
                if tick % 12 == 0 { smallest = min(smallest, windows().first { $0.owner == pid && $0.layer == 0 }?.frame.width ?? smallest) }
            } else {
                let event = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 1,
                                    wheel1: Int32(-speed / 120), wheel2: 0, wheel3: 0)
                event?.location = at
                event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event?.post(tap: .cghidEventTap)
            }
            tick += 1
        }
        if resizing {
            mouse(.leftMouseDragged, at)
            mouse(.leftMouseUp, at)
            guard smallest < frame.width - 100 else { throw Failure("dragging the corner did not resize the window") }
        }
        let shown = watcher.contentChanges(since: start).map(\.ns).filter { $0 <= end }
        guard shown.count >= 5 else { throw Failure("only \(shown.count) frames changed during \(Int(durationMs)) ms of input") }
        _ = try watcher.settle(after: end, quietMs: 400, timeoutMs: 15_000)
        _ = try checkedWindow()
        // Ending at `end` keeps a freeze that never recovers in the record.
        let gaps = zip(shown, shown.dropFirst() + [max(end, shown.last!)]).map { ms($0, $1) }
        return ["first_ms": ms(start, shown[0]), "gaps_ms": gaps, "duration_ms": ms(shown[0], end)]
    }

    func still(_ command: [String: Any]) throws -> [String: Any] {
        _ = try live().settle(after: nowNs() - 1, quietMs: command["quiet_ms"] as? Double ?? 1_000,
                              timeoutMs: command["timeout_ms"] as? Double ?? 30_000)
        return [:]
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
        case "frame": return try frame(command)
        case "act": return try act(command)
        case "type": return try type(command)
        case "motion": return try motion(command)
        case "still": return try still(command)
        case "usage": return try usage(pid)
        case "png": try live().savePNG(command["path"] as? String ?? ""); return [:]
        case "quit": return quit()
        default: throw Failure("unknown command")
        }
    }
}

// MARK: - Calibration app

final class TargetView: NSView {
    private let stallMs = Double(ProcessInfo.processInfo.environment["PERF_TARGET_STALL_MS"] ?? "") ?? 0
    private var typed = "", offset = 0.0, lastHalfSecond: UInt64 = 0
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func keyDown(with event: NSEvent) {
        Thread.sleep(forTimeInterval: stallMs / 1_000)
        if event.keyCode == 51 { typed = String(typed.dropLast()) } else { typed += event.characters ?? "" }
        needsDisplay = true
    }
    /// Two stalls a second by the clock. AppKit merges scroll events, so
    /// counting them would not give a known rate.
    override func scrollWheel(with event: NSEvent) {
        let halfSecond = nowNs() / 500_000_000
        if halfSecond != lastHalfSecond { Thread.sleep(forTimeInterval: stallMs / 1_000) }
        lastHalfSecond = halfSecond
        offset += event.scrollingDeltaY
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        NSColor.darkGray.setFill()
        for line in 0..<40 {
            let y = (Double(line) * 24 + offset).truncatingRemainder(dividingBy: 960)
            NSRect(x: 40, y: y < 0 ? y + 960 : y, width: 200 + Double(line % 7) * 40, height: 10).fill()
        }
        (typed as NSString).draw(at: NSPoint(x: 700, y: bounds.height / 2 - 8), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)])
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
