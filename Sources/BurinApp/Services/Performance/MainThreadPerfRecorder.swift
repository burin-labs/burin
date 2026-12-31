//
//  MainThreadPerfRecorder.swift
//  burin
//
//  In-app half of the IDE performance rig (`scripts/perf/ide-perf.py`). It
//  writes one JSON line for each main-thread busy period, input delivery and
//  editor span, stamped with `DispatchTime` uptime so the external driver can
//  line them up with screen changes.
//
//  It runs without `BURIN_UI_AUTOMATION`, whose 10 Hz snapshots and
//  accessibility probes would themselves show up in the measurement. It has no
//  timer: an idle app records nothing and is never woken by it.
//

import AppKit
import Foundation

@MainActor
enum MainThreadPerfRecorder {
    /// Shorter main-thread work cannot cost a frame and would swamp the log.
    private static let minimumBusyNs: UInt64 = 4_000_000

    private static var log: PerfRecordLog?
    private static var observers: [CFRunLoopObserver] = []
    private static var eventMonitor: Any?
    private static var busySince: UInt64?

    /// Call first thing in launch, so launch work is part of the record.
    static func startIfRequested() {
        guard log == nil, let path = EditorAutomationSettings.mainQueueProbePath,
              let opened = PerfRecordLog(path: path) else { return }
        log = opened
        EditorPerfSignposts.spanLog = opened
        let stallMs = EditorAutomationSettings.mainQueueProbeControlMs
        let startedAt = DispatchTime.now().uptimeNanoseconds
        busySince = startedAt
        opened.append("start", startNs: startedAt, durationMs: 0, name: "stall_control_\(stallMs)")

        // First to run after a wake and last before sleep, so the interval
        // includes Core Animation's commit (order 2,000,000).
        observe(.afterWaiting, order: CFIndex.min) {
            busySince = DispatchTime.now().uptimeNanoseconds
        }
        observe(.beforeWaiting, order: CFIndex.max) {
            guard let since = busySince else { return }
            busySince = nil
            let elapsed = DispatchTime.now().uptimeNanoseconds - since
            if elapsed >= minimumBusyNs {
                opened.append("busy", startNs: since, durationMs: Double(elapsed) / 1_000_000)
            }
        }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel, .leftMouseDown]) { event in
            let now = DispatchTime.now().uptimeNanoseconds
            let waitedMs = max(0, Double(now) / 1_000_000 - event.timestamp * 1_000)
            opened.append("input", startNs: now, durationMs: waitedMs, name: event.type == .keyDown ? "key" : "pointer")
            // The rig's positive control: a known delay the driver must find.
            if stallMs > 0, event.type == .keyDown {
                Thread.sleep(forTimeInterval: Double(stallMs) / 1_000)
            }
            return event
        }
    }

    private static func observe(
        _ activity: CFRunLoopActivity, order: CFIndex, _ body: @escaping @MainActor () -> Void
    ) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order) { _, _ in
            MainActor.assumeIsolated(body)
        }
        guard let observer else { return }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        observers.append(observer)
    }
}

/// Append-only JSON lines. Writes are batched off the caller's thread, and only
/// while there is something to write.
final class PerfRecordLog: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "com.burin.code.perf-record", qos: .utility)
    private let lock = NSLock()
    /// Guarded by `lock`.
    private var pending = ""

    init?(path: String) {
        guard FileManager.default.createFile(atPath: path, contents: nil),
              let handle = FileHandle(forWritingAtPath: path) else { return nil }
        self.handle = handle
    }

    /// `name` is written unescaped, so pass identifiers only.
    func append(_ kind: String, startNs: UInt64, durationMs: Double, name: String = "") {
        lock.lock()
        let isFirst = pending.isEmpty
        pending += "{\"kind\":\"\(kind)\",\"name\":\"\(name)\",\"ns\":\(startNs),\"ms\":\(durationMs)}\n"
        lock.unlock()
        guard isFirst else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [self] in
            lock.lock()
            let batch = pending
            pending = ""
            lock.unlock()
            try? handle.write(contentsOf: Data(batch.utf8))
        }
    }
}
