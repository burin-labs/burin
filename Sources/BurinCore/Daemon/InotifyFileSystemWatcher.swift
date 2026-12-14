//
//  InotifyFileSystemWatcher.swift
//  BurinCore
//
//  Linux backend for FileSystemWatcher using the inotify(7) subsystem.
//
//  The Linux kernel's inotify API is not natively recursive — each watch
//  covers a single directory. We walk the project root once at start(),
//  add a watch on every directory (minus the excluded set), and then react
//  to IN_CREATE|IN_ISDIR events by installing new watches on newly-created
//  subdirectories. Deleted/moved directories release their watches via
//  IN_DELETE_SELF / IN_MOVE_SELF.
//
//  Debounce semantics mirror the FSEvents backend: pending file paths are
//  accumulated on a serial queue and flushed exactly once per
//  `debounceInterval`, matching the IDE's expectations for batched refresh
//  notifications.
//
//  Only files (not directories) are reported via onChange so the metadata
//  manager's downstream fan-out stays consistent across platforms.
//

#if canImport(Glibc)

import Foundation
import Glibc

private let logger = BurinLogger(subsystem: "com.burin.code", category: "InotifyWatcher")

// inotify event mask bits we care about. The Glibc Swift module does not
// re-export these constants, so we redeclare them here with their canonical
// values from <sys/inotify.h>.
// swiftlint:disable identifier_name
private let IN_ACCESS: UInt32        = 0x0000_0001
private let IN_MODIFY: UInt32        = 0x0000_0002
private let IN_ATTRIB: UInt32        = 0x0000_0004
private let IN_CLOSE_WRITE: UInt32   = 0x0000_0008
private let IN_CLOSE_NOWRITE: UInt32 = 0x0000_0010
private let IN_OPEN: UInt32          = 0x0000_0020
private let IN_MOVED_FROM: UInt32    = 0x0000_0040
private let IN_MOVED_TO: UInt32      = 0x0000_0080
private let IN_CREATE: UInt32        = 0x0000_0100
private let IN_DELETE: UInt32        = 0x0000_0200
private let IN_DELETE_SELF: UInt32   = 0x0000_0400
private let IN_MOVE_SELF: UInt32     = 0x0000_0800

private let IN_UNMOUNT: UInt32       = 0x0000_2000
private let IN_Q_OVERFLOW: UInt32    = 0x0000_4000
private let IN_IGNORED: UInt32       = 0x0000_8000

private let IN_ISDIR: UInt32         = 0x4000_0000

private let IN_NONBLOCK_FLAG: Int32  = 0o0004000 // O_NONBLOCK
private let IN_CLOEXEC_FLAG: Int32   = 0o2000000 // O_CLOEXEC

private let WATCH_MASK: UInt32 =
    IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE |
    IN_MOVED_FROM | IN_MOVED_TO |
    IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF

// struct inotify_event is a variable-length C struct:
//     int32 wd
//     uint32 mask
//     uint32 cookie
//     uint32 len
//     char   name[len]
// Fixed header is 16 bytes; `name` follows and is len bytes (including the
// NUL terminator and any padding chosen by the kernel).
private let INOTIFY_EVENT_HEADER_SIZE = 16
// swiftlint:enable identifier_name

// `@unchecked Sendable`: every mutable field (`fd`, `readSource`,
// `watchDescriptorToPath`, `pathToWatchDescriptor`, `pendingPaths`,
// `debounceTimer`, `pendingMovedFrom`, `moveCleanupTimer`) is serialized on `queue` — start/stop
// hop through `syncOnQueue`, and the inotify read source + debounce timer fire
// their handlers on `queue`. So the instance is safe to capture in the
// `@Sendable` `setEventHandler` closures below. This mirrors the Darwin
// `FSEventsFileSystemWatcher` and the other queue-serialized BurinCore backends;
// without it, the `[weak self]` captures in the read/timer handlers warn under
// complete concurrency checking (a Linux-only diagnostic — this file is
// `#if canImport(Glibc)`, so the macOS build never compiles it).
internal final class InotifyFileSystemWatcher: FileSystemWatcherBackend, @unchecked Sendable {
    private static let queueKey = DispatchSpecificKey<Void>()

    /// Window for pairing an `IN_MOVED_FROM` with a matching `IN_MOVED_TO`
    /// before the subtree is treated as having moved out of the tree.
    ///
    /// Internal rather than private so the Linux watcher tests can wait
    /// exactly one grace window off this value instead of hard-coding a sleep
    /// that silently stops covering the case if the window is ever retuned.
    internal static let movePairGraceSeconds: TimeInterval = 0.05
    private static let movePairGrace: DispatchTimeInterval = .milliseconds(
        Int(movePairGraceSeconds * 1000)
    )

    private struct PendingMove {
        let path: String
        let deadline: DispatchTime
    }

    private let path: String
    private let excludedDirs: Set<String>
    private let debounceInterval: TimeInterval
    private let includeDirectoryEvents: Bool
    var onChange: (([String]) -> Void)?

    private let queue = DispatchQueue(label: "com.burin.code.fswatcher.inotify", qos: .utility)
    /// Raw reads from the kernel, counted before filtering, so a liveness
    /// probe can tell an attached-but-dead watcher from a quiet tree
    /// (bc#8875). Parity with the FSEvents backend; its own lock for the same
    /// reason, so a reader never blocks behind the delivery it measures.
    private let rawBatches = MutexBox<UInt64>(initialState: 0)
    /// The one file name a liveness probe is waiting for, or nil.
    private let armedProbe = MutexBox<FileSystemDeliveryProbe?>(initialState: nil)
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var watchDescriptorToPath: [Int32: String] = [:]
    private var pathToWatchDescriptor: [String: Int32] = [:]
    private var pendingPaths = Set<String>()
    private var debounceTimer: DispatchSourceTimer?

    // Directory renames within the watched tree surface as a pair of
    // IN_MOVED_FROM / IN_MOVED_TO events in the parent watch, correlated by a
    // shared non-zero `cookie`. We stash the old path of each IN_MOVED_FROM
    // here, keyed by cookie, so the matching IN_MOVED_TO can prefix-rewrite the
    // moved subtree's watch paths. Mutated only on `queue`; unmatched entries
    // expire after the bounded move-pair window.
    private var pendingMovedFrom: [UInt32: PendingMove] = [:]
    private var moveCleanupTimer: DispatchSourceTimer?
    private var moveCleanupGeneration: UInt64 = 0

    /// See `FileSystemWatcher.init(path:excludedDirs:debounceInterval:livenessProbeDirectory:)`.
    /// Held standardized so the watch is placed on the same spelling the
    /// recursive walk would have used.
    private let livenessProbeDirectory: String?

    init(
        path: String,
        excludedDirs: Set<String>,
        debounceInterval: TimeInterval,
        livenessProbeDirectory: String? = nil,
        includeDirectoryEvents: Bool = false
    ) {
        self.path = (path as NSString).standardizingPath
        self.excludedDirs = excludedDirs
        self.debounceInterval = debounceInterval
        self.includeDirectoryEvents = includeDirectoryEvents
        self.livenessProbeDirectory = livenessProbeDirectory
            .map { ($0 as NSString).standardizingPath }
        queue.setSpecific(key: Self.queueKey, value: ())
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    func start() {
        syncOnQueue { self.startLocked() }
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

    /// Whether an inotify instance is currently open. The descriptor is the
    /// same fact the FSEvents backend reports through its stream: a watcher
    /// that never attached must not read as a live watcher over a quiet tree.
    var rawEventBatches: UInt64 { rawBatches.withLock { $0 } }

    func armDeliveryProbe(_ probe: FileSystemDeliveryProbe) {
        armedProbe.withLock { $0 = probe }
    }

    func disarmDeliveryProbe() {
        armedProbe.withLock { $0 = nil }
    }

    var isWatching: Bool {
        var attached = false
        syncOnQueue { attached = self.fd >= 0 }
        return attached
    }

    private func startLocked() {
        guard fd < 0 else { return }

        // inotify_init1 is available in Glibc. Request non-blocking +
        // close-on-exec so we don't leak the fd into child processes
        // (harn, LSP servers, etc.).
        let newFd = inotify_init1(IN_NONBLOCK_FLAG | IN_CLOEXEC_FLAG)
        if newFd < 0 {
            let err = String(cString: strerror(errno))
            logger.error("inotify_init1 failed for \(self.path): \(err)")
            return
        }
        self.fd = newFd

        // Recursive initial walk.
        addWatchesRecursively(at: self.path)

        // One non-recursive watch on the liveness-probe directory, which the
        // walk above deliberately skipped. Without it a probe written into an
        // excluded directory can never be observed on Linux, so a healthy
        // watcher would report itself dead. Events from here still pass
        // through the same exclusion filter, so they add delivery evidence
        // and nothing else.
        if let probeDirectory = livenessProbeDirectory,
            pathToWatchDescriptor[probeDirectory] == nil {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: probeDirectory, isDirectory: &isDir),
                isDir.boolValue {
                addWatch(forDirectory: probeDirectory)
            }
        }

        // Read loop on the inotify fd via DispatchSourceRead.
        let source = DispatchSource.makeReadSource(fileDescriptor: newFd, queue: queue)
        source.setEventHandler { [weak self] in self?.drainInotify() }
        source.setCancelHandler { Glibc.close(newFd) }
        source.resume()
        self.readSource = source

        logger.info("Started inotify watcher for \(self.path) (\(self.watchDescriptorToPath.count) watches)")
    }

    private func stopLocked() {
        debounceTimer?.cancel()
        debounceTimer = nil
        cancelMoveCleanupTimer()
        readSource?.cancel()
        readSource = nil
        fd = -1
        watchDescriptorToPath.removeAll()
        pathToWatchDescriptor.removeAll()
        pendingPaths.removeAll()
        pendingMovedFrom.removeAll()
    }

    // MARK: - Watch management

    private func addWatchesRecursively(at root: String) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
            return
        }
        addWatch(forDirectory: root)

        // DFS into subdirectories, respecting the excluded-dirs set.
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: root),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return }

        for case let url as URL in enumerator {
            let lastComponent = url.lastPathComponent
            if excludedDirs.contains(lastComponent) {
                enumerator.skipDescendants()
                continue
            }
            let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey])
            if resourceValues?.isDirectory == true {
                addWatch(forDirectory: url.path)
            }
        }
    }

    private func addWatch(forDirectory dirPath: String) {
        guard pathToWatchDescriptor[dirPath] == nil else { return }
        let wd = dirPath.withCString { cStr in
            inotify_add_watch(fd, cStr, WATCH_MASK)
        }
        if wd < 0 {
            let err = String(cString: strerror(errno))
            logger.debug("inotify_add_watch failed for \(dirPath): \(err)")
            return
        }
        watchDescriptorToPath[wd] = dirPath
        pathToWatchDescriptor[dirPath] = wd
    }

    private func removeWatch(wd: Int32) {
        guard let dirPath = watchDescriptorToPath.removeValue(forKey: wd) else { return }
        pathToWatchDescriptor.removeValue(forKey: dirPath)
        _ = inotify_rm_watch(fd, wd)
    }

    /// Returns true when `path` is exactly `prefix` or a descendant of it.
    private func isPathAtOrUnder(_ path: String, prefix: String) -> Bool {
        path == prefix || path.hasPrefix(prefix + "/")
    }

    /// Rewrite every tracked watch whose directory is at or under `oldPrefix`
    /// to the corresponding path under `newPrefix`, keeping the (still valid)
    /// watch descriptors. inotify preserves child wds across a same-filesystem
    /// rename, so only the cached paths are stale after a directory move.
    private func remapWatchSubtree(oldPrefix: String, newPrefix: String) {
        let affected = watchDescriptorToPath.filter { isPathAtOrUnder($0.value, prefix: oldPrefix) }
        for (wd, oldDir) in affected {
            let suffix = String(oldDir.dropFirst(oldPrefix.count))
            let newDir = newPrefix + suffix
            pathToWatchDescriptor.removeValue(forKey: oldDir)
            watchDescriptorToPath[wd] = newDir
            pathToWatchDescriptor[newDir] = wd
        }
    }

    /// Drop every watch at or under `prefix`. Used when a watched directory
    /// moves out of the tree (its subtree's wds would otherwise linger with
    /// stale paths).
    private func dropWatchSubtree(prefix: String) {
        let descriptors = watchDescriptorToPath
            .filter { isPathAtOrUnder($0.value, prefix: prefix) }
            .map { $0.key }
        for wd in descriptors {
            removeWatch(wd: wd)
        }
    }

    /// Drop moves whose matching event did not arrive within the bounded pair
    /// window. Move pairs may cross nonblocking read drains, so cleanup cannot
    /// run synchronously at the end of one drain without losing live watches.
    private func finalizeExpiredMoves() {
        cancelMoveCleanupTimer()
        let now = DispatchTime.now().uptimeNanoseconds
        let expired = pendingMovedFrom.filter { $0.value.deadline.uptimeNanoseconds <= now }
        for (cookie, move) in expired {
            dropWatchSubtree(prefix: move.path)
            pendingMovedFrom.removeValue(forKey: cookie)
        }
        scheduleMoveCleanup()
    }

    private func cancelMoveCleanupTimer() {
        moveCleanupGeneration &+= 1
        moveCleanupTimer?.cancel()
        moveCleanupTimer = nil
    }

    private func scheduleMoveCleanup() {
        cancelMoveCleanupTimer()
        guard let deadline = pendingMovedFrom.values
            .map(\.deadline)
            .min(by: { $0.uptimeNanoseconds < $1.uptimeNanoseconds }) else { return }
        let generation = moveCleanupGeneration
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: deadline)
        timer.setEventHandler { [weak self] in
            guard let self, self.moveCleanupGeneration == generation else { return }
            self.finalizeExpiredMoves()
        }
        timer.resume()
        moveCleanupTimer = timer
    }

    /// Walk a freshly-watched subtree and queue every regular file it already
    /// contains for the next debounced flush. Recovers file events that were
    /// lost because the subtree existed before its watch did (atomic nested
    /// creation) or because the kernel dropped the queue (IN_Q_OVERFLOW).
    private func enqueueExistingFiles(under directory: String) {
        let files = FileSystemWatcher.enumerateFiles(under: directory, excludedDirs: excludedDirs)
        let reportable = files.filter {
            !FileSystemWatcher.isPathExcluded($0, underRoot: path, excludedDirs: excludedDirs)
        }
        guard !reportable.isEmpty else { return }
        pendingPaths.formUnion(reportable)
        scheduleDebouncedFlush()
    }

    // MARK: - Read loop

    private func drainInotify() {
        // Read as much as is currently available. inotify events can be
        // up to NAME_MAX + header bytes long; using a 64 KiB buffer gives
        // us headroom for large burst writes.
        let bufferSize = 65_536
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        while true {
            let n = buffer.withUnsafeMutableBufferPointer { ptr -> Int in
                return Glibc.read(fd, ptr.baseAddress, bufferSize)
            }
            if n < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                let msg = String(cString: strerror(err))
                logger.error("inotify read failed: \(msg)")
                return
            }
            if n == 0 { return }
            // The daemon spoke. Counted before any filtering, so a batch whose
            // events are all dropped still proves delivery works.
            rawBatches.withLock { $0 &+= 1 }

            var offset = 0
            while offset + INOTIFY_EVENT_HEADER_SIZE <= n {
                let wd = loadInt32(from: buffer, at: offset)
                let mask = loadUInt32(from: buffer, at: offset + 4)
                let cookie = loadUInt32(from: buffer, at: offset + 8)
                let len = loadUInt32(from: buffer, at: offset + 12)
                let nameStart = offset + INOTIFY_EVENT_HEADER_SIZE
                let nameEnd = nameStart + Int(len)
                guard nameEnd <= n else { break }

                var name = ""
                if len > 0 {
                    // The name is NUL-padded; strip trailing zeros.
                    let nameBytes = Array(buffer[nameStart..<nameEnd])
                    if let firstNul = nameBytes.firstIndex(of: 0) {
                        // Kernel guarantees valid UTF-8 filenames; non-failable decoding is intentional.
                        name = String(decoding: nameBytes[0..<firstNul], as: UTF8.self) // swiftlint:disable:this optional_data_string_conversion
                    } else {
                        name = String(decoding: nameBytes, as: UTF8.self) // swiftlint:disable:this optional_data_string_conversion
                    }
                }

                // Correlate before any filtering, on the full path. inotify
                // hands us a watch descriptor and a bare name, so the path is
                // rebuilt from the directory this watch was placed on. The
                // probe's directory is excluded from change semantics, so this
                // never turns a probe into an instruction edit.
                if !name.isEmpty, let probe = armedProbe.withLock({ $0 }),
                   let probeDir = watchDescriptorToPath[wd] {
                    probe.markDelivered(
                        deliveredPath: (probeDir as NSString).appendingPathComponent(name)
                    )
                }

                handleEvent(wd: wd, mask: mask, cookie: cookie, name: name)
                offset = nameEnd
            }
        }
    }

    private func handleEvent(wd: Int32, mask: UInt32, cookie: UInt32, name: String) {
        if (mask & IN_Q_OVERFLOW) != 0 {
            logger.warning("inotify queue overflow; some events may have been lost")
            // Dropped events can include IN_CREATE|IN_ISDIR, leaving newly
            // created subdirectories unwatched, and IN_MODIFY/IN_CLOSE_WRITE for
            // files we would otherwise report. Re-run the recursive walk
            // (idempotent via the pathToWatchDescriptor guard) to reinstall any
            // missing watches, then re-enqueue the whole tree so downstream
            // re-reads it. Symmetric to the FSEvents MustScanSubDirs rescan.
            addWatchesRecursively(at: path)
            enqueueDirectoryEvent(path)
            enqueueExistingFiles(under: path)
            return
        }
        if (mask & IN_IGNORED) != 0 {
            removeWatch(wd: wd)
            return
        }

        guard let dirPath = watchDescriptorToPath[wd] else { return }

        let fullPath = name.isEmpty
            ? dirPath
            : (dirPath as NSString).appendingPathComponent(name)

        let isDirEvent = (mask & IN_ISDIR) != 0

        // Directory moved into this watch. If it was renamed from elsewhere in
        // the tree (matching cookie), the subtree's existing child watches are
        // still valid but cache stale old paths — prefix-rewrite them. Then
        // (idempotently) walk the new subtree to pick up any directories that
        // were never watched (e.g. moved in from outside the tree).
        if isDirEvent && (mask & IN_MOVED_TO) != 0 {
            var matchedMove = false
            if excludedDirs.contains(name) {
                if let move = pendingMovedFrom.removeValue(forKey: cookie) {
                    dropWatchSubtree(prefix: move.path)
                    scheduleMoveCleanup()
                }
                return
            }
            if cookie != 0, let move = pendingMovedFrom.removeValue(forKey: cookie) {
                matchedMove = true
                remapWatchSubtree(oldPrefix: move.path, newPrefix: fullPath)
                scheduleMoveCleanup()
            }
            addWatchesRecursively(at: fullPath)
            enqueueDirectoryEvent(fullPath)
            if !matchedMove {
                // A subtree moved in from outside has no pre-existing watches.
                // Files may be created or changed between the rename syscall
                // and this handler installing its recursive watches, so recover
                // the current files just like the IN_CREATE race path below.
                enqueueExistingFiles(under: fullPath)
            }
            return
        }

        // Directory created → recursively watch the new subtree so we keep
        // seeing deeper events. An atomic nested-tree creation (mkdir -p a/b/c,
        // git checkout, tar -x, pnpm install) makes a/b/c before the watch on
        // `a` exists, so the deeper IN_CREATEs never arrive: a single
        // non-recursive addWatch would leave b and c unwatched and lose every
        // later change under them. Because the children created in that race
        // window also had their own creation events lost, enumerate the subtree
        // and report the already-present files through the normal pending/flush
        // path (matching the sibling IN_MOVED_TO branch's recursive walk).
        if isDirEvent && (mask & IN_CREATE) != 0 {
            if !excludedDirs.contains(name) {
                addWatchesRecursively(at: fullPath)
                enqueueDirectoryEvent(fullPath)
                enqueueExistingFiles(under: fullPath)
            }
            return
        }

        // Directory moved out of this watch. Defer cleanup: a matching
        // IN_MOVED_TO (a rename within the tree) may arrive in a later read and
        // will consume the cookie to remap the subtree. Anything still pending
        // after the bounded pairing window moved out of the tree.
        if isDirEvent && (mask & IN_MOVED_FROM) != 0 {
            enqueueDirectoryEvent(fullPath)
            if cookie != 0 {
                pendingMovedFrom[cookie] = PendingMove(
                    path: fullPath,
                    deadline: .now() + Self.movePairGrace
                )
                scheduleMoveCleanup()
            } else {
                dropWatchSubtree(prefix: fullPath)
            }
            return
        }

        // Directory removed / self-moved → drop its watch (kernel usually
        // sends IN_IGNORED right after, but be defensive).
        if isDirEvent && (mask & (IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF)) != 0 {
            enqueueDirectoryEvent(fullPath)
            if let subWd = pathToWatchDescriptor[fullPath] {
                removeWatch(wd: subWd)
            }
            return
        }

        // Skip events inside excluded directories. Match only on components
        // *relative to the watched root* (see FileSystemWatcher.isPathExcluded):
        // a naive any-component check would also drop events when the root
        // itself lives under a directory named like an excluded one.
        // A subtree waiting for move-cookie correlation has no trustworthy
        // absolute path yet. Suppress child events until it is either remapped
        // inside the root or expired as a move out; otherwise the grace period
        // could report a stale pre-move path.
        let pathIsPendingMove = pendingMovedFrom.values.contains { pending in
            isPathAtOrUnder(fullPath, prefix: pending.path)
        }
        if FileSystemWatcher.isPathExcluded(fullPath, underRoot: path, excludedDirs: excludedDirs)
            || pathIsPendingMove {
            return
        }

        // File-level change: queue it for the next debounced flush.
        pendingPaths.insert(fullPath)
        scheduleDebouncedFlush()
    }

    // MARK: - Debounce

    private func enqueueDirectoryEvent(_ path: String) {
        guard includeDirectoryEvents else { return }
        pendingPaths.insert(path)
        scheduleDebouncedFlush()
    }

    private func scheduleDebouncedFlush() {
        debounceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + debounceInterval)
        timer.setEventHandler { [weak self] in self?.flushPendingChanges() }
        timer.resume()
        debounceTimer = timer
    }

    private func flushPendingChanges() {
        let paths = Array(pendingPaths)
        pendingPaths.removeAll()
        guard !paths.isEmpty else { return }
        logger.debug("File changes detected: \(paths.count) file(s)")
        onChange?(paths)
    }

    private func loadInt32(from buffer: [UInt8], at offset: Int) -> Int32 {
        buffer.withUnsafeBytes { rawBuffer in
            rawBuffer.loadUnaligned(fromByteOffset: offset, as: Int32.self)
        }
    }

    private func loadUInt32(from buffer: [UInt8], at offset: Int) -> UInt32 {
        buffer.withUnsafeBytes { rawBuffer in
            rawBuffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }
    }
}

#endif
