//
//  FSEventsFileSystemWatcher.swift
//  BurinCore
//
//  FSEvents-based directory watcher for the daemon on Apple platforms.
//  Mirrors the original FileSystemWatcher.swift implementation byte-for-byte;
//  the only behavior change is that it now conforms to the internal
//  FileSystemWatcherBackend protocol so the cross-platform façade can pick
//  it at compile time.
//

#if canImport(Darwin)

import Foundation

private let logger = BurinLogger(subsystem: "com.burin.code", category: "FSEventsWatcher")

// `@unchecked Sendable`: every mutable field (`stream`, `pendingPaths`,
// `debounceTimer`, `onChange`) is serialized on `queue` — start/stop/deinit hop
// through `queue.sync` and the FSEvents callback + debounce timer run on
// `queue` (the stream's dispatch queue, set via FSEventStreamSetDispatchQueue)
// — so the instance is safe to hand to the C callback context. The callback
// mutates `pendingPaths`/`debounceTimer` inline because it already runs on
// `queue`. This matches the other queue-serialized backends in BurinCore.
internal final class FSEventsFileSystemWatcher: FileSystemWatcherBackend, @unchecked Sendable {
    private static let queueKey = DispatchSpecificKey<Void>()

    private let path: String
    private let excludedDirs: Set<String>
    private let debounceInterval: TimeInterval
    private let includeDirectoryEvents: Bool
    var onChange: (([String]) -> Void)?

    private var stream: FSEventStreamRef?
    private var pendingPaths = FileSystemWatcher.PendingPathBatch()
    private var debounceTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.burin.code.fswatcher", qos: .utility)
    /// Raw batches from the kernel, counted before filtering (bc#8875). Its
    /// own lock rather than `queue`, because a liveness probe reads it from
    /// another thread while the callback is writing it, and making the reader
    /// hop onto `queue` would block behind the very delivery it is measuring.
    private let rawBatches = MutexBox<UInt64>(initialState: 0)
    /// The one file name a liveness probe is waiting for, or nil. Same
    /// reasoning as `rawBatches` for the separate lock.
    private let armedProbe = MutexBox<FileSystemDeliveryProbe?>(initialState: nil)

    init(
        path: String,
        excludedDirs: Set<String>,
        debounceInterval: TimeInterval,
        includeDirectoryEvents: Bool = false
    ) {
        self.path = path
        self.excludedDirs = excludedDirs
        self.debounceInterval = debounceInterval
        self.includeDirectoryEvents = includeDirectoryEvents
        queue.setSpecific(key: Self.queueKey, value: ())
    }

    deinit {
        stop()
    }

    func start() {
        // Serialize stream/timer mutation with FSEvents callback delivery on
        // `queue` (mirrors the inotify backend). Without this, start()/stop()/
        // deinit run off-queue and race the callback + debounce timer that run
        // on `queue` — tearing down `stream`/`debounceTimer` mid-callback (a
        // data race, plus a use-after-free of `self` via the FSEvents context
        // pointer if the callback outlives teardown).
        syncOnQueue { self.startLocked() }
    }

    private func startLocked() {
        guard stream == nil else { return }

        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()

        let paths = [path] as CFArray
        let flags: FSEventStreamCreateFlags =
            UInt32(kFSEventStreamCreateFlagUseCFTypes) |
            UInt32(kFSEventStreamCreateFlagFileEvents) |
            UInt32(kFSEventStreamCreateFlagNoDefer)

        // Capture the cursor before starting the stream. SinceNow can begin
        // after start() returns and miss the first edits while it attaches.
        guard let eventStream = FSEventStreamCreate(
            nil,
            FSEventsFileSystemWatcher.callback,
            &context,
            paths,
            FSEventsGetCurrentEventId(),
            debounceInterval,
            flags
        ) else {
            logger.error("Failed to create FSEventStream for \(self.path)")
            return
        }

        FSEventStreamSetDispatchQueue(eventStream, queue)
        // The result used to be discarded. A stream that failed to start is
        // then indistinguishable from one watching a quiet directory: both
        // report nothing forever. Record it, and do not keep a stream that
        // never attached, so `isWatching` cannot claim a watch that does not
        // exist (bc#8811).
        guard FSEventStreamStart(eventStream) else {
            FSEventStreamInvalidate(eventStream)
            FSEventStreamRelease(eventStream)
            logger.error("FSEventStreamStart refused to attach a watch for \(self.path)")
            return
        }
        stream = eventStream
        logger.info("Started file watcher for \(self.path)")
    }

    /// Whether a stream is currently attached. Written and read on `queue`
    /// like every other mutable field.
    var rawEventBatches: UInt64 { rawBatches.withLock { $0 } }

    func armDeliveryProbe(_ probe: FileSystemDeliveryProbe) {
        armedProbe.withLock { $0 = probe }
    }

    func disarmDeliveryProbe() {
        armedProbe.withLock { $0 = nil }
    }

    var isWatching: Bool {
        var attached = false
        syncOnQueue { attached = self.stream != nil }
        return attached
    }

    func stop() {
        syncOnQueue { self.stopLocked() }
    }

    private func syncOnQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            body()
        } else {
            queue.sync(execute: body)
        }
    }

    private func stopLocked() {
        debounceTimer?.cancel()
        debounceTimer = nil
        // Drop any paths accumulated before stop() so they don't survive to
        // flush on the next start() (mirrors inotify's stopLocked).
        pendingPaths.removeAll()
        if let stream = stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            logger.info("Stopped file watcher for \(self.path)")
        }
    }

    // MARK: - FSEvents Callback

    private static let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
        guard let info = info else { return }
        let watcher = Unmanaged<FSEventsFileSystemWatcher>.fromOpaque(info).takeUnretainedValue()

        // Before any filtering, and before the guard below: this counts that
        // the daemon spoke at all, which is what a liveness probe needs. A
        // batch whose paths are all filtered out still proves delivery works.
        watcher.rawBatches.withLock { $0 &+= 1 }

        guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }

        // Correlate before filtering. The probe's file lives in an excluded
        // directory on purpose, so it never reaches the change filter below.
        if let probe = watcher.armedProbe.withLock({ $0 }) {
            for eventPath in paths {
                probe.markDelivered(deliveredPath: eventPath)
            }
        }

        let relevantPaths = watcher.relevantPaths(
            in: Array(paths.prefix(numEvents)),
            flags: (0..<numEvents).map { eventFlags[$0] }
        )
        guard !relevantPaths.isEmpty else { return }

        // The callback already runs on `queue` (FSEventStreamSetDispatchQueue),
        // so mutate the pending batch and (re)schedule the flush inline, exactly
        // as inotify's handleEvent does. A redundant `queue.async` here would
        // let a concurrent stop() (queue.sync { stopLocked() }) order between
        // this callback and its async block: stopLocked would cancel the timer
        // and tear down the stream, then the stale block would schedule a NEW
        // timer that fires onChange after stop().
        watcher.enqueueChanges(relevantPaths)
    }

    /// The paths in one delivered batch that are changes this watcher reports.
    /// Pure over the batch and the file system, so the sentinel and overflow
    /// rules are testable without the OS event service.
    internal func relevantPaths(in paths: [String], flags eventFlags: [FSEventStreamEventFlags]) -> [String] {
        var relevantPaths: [String] = []
        for index in paths.indices where index < eventFlags.count {
            let eventPath = paths[index]
            let flags = eventFlags[index]

            // The stream starts from an event-id cursor rather than SinceNow,
            // so FSEvents ends its history replay with a HistoryDone sentinel
            // that names the watched root. It marks a position in the stream,
            // not a change; reported, it reads as "the whole root changed" on
            // every start, which re-walks the tree and drops every file-tree
            // caption each time the Files sidebar appears.
            if (flags & UInt32(kFSEventStreamEventFlagHistoryDone)) != 0 {
                continue
            }

            // Overflow: when FSEvents cannot enumerate every change it delivers
            // the affected DIRECTORY path with MustScanSubDirs set (and, for
            // dropped events, UserDropped / KernelDropped) instead of the
            // individual files. That bare directory path would otherwise hit the
            // .existingDirectory disposition and be filtered out, silently
            // losing the whole batch. Enumerate the flagged subtree and enqueue
            // its current files so downstream still sees the changes. Symmetric
            // to the inotify IN_Q_OVERFLOW rescan.
            let mustScan = (flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs)) != 0
            let userDropped = (flags & UInt32(kFSEventStreamEventFlagUserDropped)) != 0
            let kernelDropped = (flags & UInt32(kFSEventStreamEventFlagKernelDropped)) != 0
            if mustScan || userDropped || kernelDropped {
                if includeDirectoryEvents { relevantPaths.append(eventPath) }
                relevantPaths.append(contentsOf: FileSystemWatcher.enumerateFiles(
                    under: eventPath,
                    excludedDirs: excludedDirs
                ))
                continue
            }

            let wasRemoved = (flags & UInt32(kFSEventStreamEventFlagItemRemoved)) != 0
            let wasRenamed = (flags & UInt32(kFSEventStreamEventFlagItemRenamed)) != 0

            let disposition: FileSystemWatcher.EventDisposition
            if wasRemoved || wasRenamed {
                disposition = .removedOrRenamed
            } else {
                // Only track actual files (not directories) for existing paths.
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: eventPath, isDirectory: &isDir) {
                    disposition = isDir.boolValue ? .existingDirectory : .existingFile
                } else {
                    disposition = .missingOrUnknown
                }
            }

            if FileSystemWatcher.shouldReportEvent(
                eventPath,
                underRoot: path,
                excludedDirs: excludedDirs,
                disposition: disposition,
                includeDirectoryEvents: includeDirectoryEvents
            ) {
                relevantPaths.append(eventPath)
            }
        }

        return relevantPaths
    }

    /// Queue a batch through the same debounce path used by FSEvents delivery.
    /// Internal so deterministic teardown tests can exercise the timer handler
    /// without depending on kernel event-delivery latency.
    internal func enqueueChanges(_ paths: [String]) {
        syncOnQueue {
            pendingPaths.formUnion(paths)
            scheduleDebouncedFlush()
        }
    }

    private func scheduleDebouncedFlush() {
        debounceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + debounceInterval)
        timer.setEventHandler { [weak self] in
            self?.flushPendingChanges()
        }
        timer.resume()
        debounceTimer = timer
    }

    private func flushPendingChanges() {
        let paths = pendingPaths.drain()
        guard !paths.isEmpty else { return }

        logger.debug("File changes detected: \(paths.count) file(s)")
        onChange?(paths)
    }
}

#endif
