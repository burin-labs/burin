//
//  FileSystemWatcher.swift
//  BurinCore
//
//  Cross-platform directory watcher facade used by the Burin daemon.
//
//  The public API — `init(path:excludedDirs:debounceInterval:)`, mutable
//  `onChange` closure, `start()`, `stop()` — is unchanged from the original
//  FSEvents-only implementation. Under the hood it dispatches to a
//  platform-specific backend:
//
//    • macOS / iOS  → FSEventsFileSystemWatcher (CoreServices FSEventStream)
//    • Linux        → InotifyFileSystemWatcher (Glibc inotify + DispatchSource)
//    • Other        → NoopFileSystemWatcher (no events; safe default)
//
//  All backends preserve the same debounce-and-batch semantics: rapid
//  changes are coalesced into a single onChange callback fired at most once
//  per `debounceInterval`, with the excluded-dirs set filtering out build
//  artifacts (.git, node_modules, .build, …).
//
//  ── Hostlib migration plan ──
//
//  Harn release v0.7.44 shipped native cross-platform `fs_watch`
//  builtins (`hostlib_fs_watch_subscribe`, `hostlib_fs_watch_unsubscribe`)
//  via the `notify` crate. They cover macOS, Linux, and Windows from a
//  single Rust implementation, eliminating the need for the per-OS
//  Swift backends below for *agent-loop-driven* file watching.
//
//  This facade is NOT migrated because its consumers are long-lived Swift
//  processes (the daemon and project-local reminder-rule reloads) that cannot
//  call the harn-hostlib builtin directly without a Swift→Rust FFI binding to
//  `harn_hostlib::fs_watch`. The Swift-side migration is gated on:
//    1. A Swift FFI binding to `harn-hostlib` (separate scoped task);
//    2. The harn-parser publishing `hostlib_fs_watch_*` signatures so
//       any Harn-side consumer can also call the native builtin
//       (currently blocked, see `lib/host/workspace.harn` header).
//
//  Until both land, FSEvents stays the macOS daemon path and inotify
//  stays the Linux daemon path. Each backend is small enough (~150 LOC
//  for FSEvents, ~325 LOC for inotify) and battle-tested in production.
//

import Foundation

/// Internal contract every backend implements. Keeps the façade simple.
internal protocol FileSystemWatcherBackend: AnyObject {
    var onChange: (([String]) -> Void)? { get set }
    func start()
    func stop()

    /// Whether the last `start()` actually attached a watch.
    ///
    /// The FSEvents backend used to discard `FSEventStreamStart`'s result, so a
    /// backend that never watched anything was indistinguishable from one
    /// watching a directory nobody touched: both report no events forever. This
    /// makes the distinction readable. It is a diagnostic fact, not a health
    /// check — a watcher that started successfully can still deliver its first
    /// event seconds later on a loaded host (bc#8811).
    var isWatching: Bool { get }

    /// How many raw event batches the kernel has delivered to this backend,
    /// counted BEFORE any filtering.
    ///
    /// Attachment is not liveness. bc#8875: a starved `fseventsd` accepted the
    /// stream and then delivered nothing for two minutes, so `isWatching`
    /// stayed true while the watcher was dead. Callers that need to know the
    /// daemon is answering write something and watch this advance, which is a
    /// measured fact rather than one inferred from a successful start.
    ///
    /// Counted before filtering on purpose: a liveness probe should be able to
    /// use a path the semantic filters drop, so proving the daemon is alive
    /// never means faking a change the product would act on.
    var rawEventBatches: UInt64 { get }

    /// Watch for one specific file name in the raw stream, before filtering.
    ///
    /// The batch counter proves the daemon spoke, not that it spoke about the
    /// caller's write. On a busy project an unrelated queued event advances it
    /// within milliseconds, so a starved watcher reads as live and leaves
    /// fallback while serving stale rules. A probe that names its own file is
    /// the difference between "something happened" and "my write was
    /// delivered".
    ///
    /// Matched on the full path. The probe's file name is fixed
    /// (`.burin/watch-probe`), so a last-component match would accept a file
    /// of that name anywhere in the project and hand back the same false
    /// liveness this replaced. The probe carries every spelling of its own
    /// path instead, because the two backends reconstruct paths differently
    /// and macOS reports `/private`-prefixed paths for `/var`; comparison is a
    /// set membership test, so it costs no syscall per event. Only an armed
    /// path is recorded, so this cannot grow with project activity.
    func armDeliveryProbe(_ probe: FileSystemDeliveryProbe)

    /// Stop recording. Called when a probe ends, whatever its verdict.
    func disarmDeliveryProbe()
}

/// Evidence that the kernel reported one specific file.
///
/// Set by the backend from its event thread and read by the prober, so the
/// flag is behind a lock rather than shared as plain state.
public final class FileSystemDeliveryProbe {

    /// Every spelling of the armed path that a backend might deliver.
    ///
    /// Computed once at arming, so matching an event is a hash lookup and
    /// never a filesystem call on the event thread. Symlink resolution is what
    /// makes `/var/...` and `/private/var/...` the same file to a person and
    /// two different strings to a comparison.
    public let acceptedPaths: Set<String>

    private let delivered = MutexBox<Bool>(initialState: false)

    public init(path: String) {
        let url = URL(fileURLWithPath: path)
        // Resolve the PARENT, not the file. The probe is armed before the file
        // is written, and `resolvingSymlinksInPath` returns a path that does
        // not exist unchanged — which on macOS meant the `/private/var`
        // spelling FSEvents actually delivers was never in this set, and every
        // healthy watcher read as stalled. The parent directory exists at
        // arming, so resolving it and re-appending the name gives the spelling
        // the backend uses.
        let parent = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        var spellings: Set<String> = [path, url.standardizedFileURL.path]
        // `realpath`, not Foundation's symlink resolution. Measured on macOS:
        // `resolvingSymlinksInPath` left `/var/folders/...` untouched, so the
        // `/private/var/folders/...` spelling FSEvents delivers was missing
        // from this set and every healthy watcher read as stalled. NSString's
        // variant is worse — it is documented to strip `/private` back off.
        if let resolved = realpath(parent.path, nil) {
            spellings.insert(
                (String(cString: resolved) as NSString).appendingPathComponent(name)
            )
            free(resolved)
        }
        self.acceptedPaths = spellings
    }

    /// Whether the raw stream has reported this path since the probe was armed.
    public var isDelivered: Bool { delivered.withLock { $0 } }

    /// Called by a backend when a raw event names this exact file.
    public func markDelivered(deliveredPath: String) {
        guard acceptedPaths.contains(deliveredPath) else { return }
        delivered.withLock { $0 = true }
    }
}

public final class FileSystemWatcher {

    public static let defaultExcludedDirs: Set<String> = [
        ".burin", ".git", "node_modules", ".build", "build", "dist",
        "__pycache__", ".tox", ".venv", "venv", ".mypy_cache",
        "target", "Pods", "DerivedData", ".swiftpm", ".cache"
    ]

    /// Decide whether an event path falls inside an excluded directory.
    ///
    /// The match is scoped to components *relative to the watched root* and uses
    /// exact name equality. This is deliberately narrower than a naive
    /// `path.components.contains(where: excludedDirs.contains)`, which has two
    /// bugs:
    ///
    ///   1. It inspects the watched root's own ancestor components, so watching
    ///      a project that happens to live under a directory named `build`,
    ///      `target`, `node_modules`, … would silently drop *every* event.
    ///   2. By exact-matching the configured names it never confuses a sibling
    ///      name with an excluded one — e.g. a file under `src/build/` is kept
    ///      when `build` is not in `excludedDirs`, even though `.build` is.
    ///
    /// Excluded directories are still matched at *any depth within the tree*
    /// (a nested `node_modules/` is excluded), matching the inotify backend's
    /// recursive-walk `skipDescendants` behavior. Paths outside `root` are not
    /// considered excluded by this helper.
    internal static func isPathExcluded(
        _ eventPath: String,
        underRoot root: String,
        excludedDirs: Set<String>
    ) -> Bool {
        guard !excludedDirs.isEmpty else { return false }

        let normalizedRoot = (root as NSString).standardizingPath
        let normalizedPath = (eventPath as NSString).standardizingPath

        // Only inspect components *below* the watched root. Ancestor components
        // of the root (which the agent never configured) must not trigger an
        // exclusion. Anything that is not under the root is left to the caller.
        let relative: Substring
        if normalizedPath == normalizedRoot {
            relative = ""
        } else if normalizedPath.hasPrefix(normalizedRoot + "/") {
            relative = normalizedPath.dropFirst(normalizedRoot.count + 1)
        } else {
            // Outside the watched root; nothing root-relative to exclude on.
            relative = Substring(normalizedPath)
        }

        return relative
            .split(separator: "/", omittingEmptySubsequences: true)
            .contains { excludedDirs.contains(String($0)) }
    }

    internal enum EventDisposition {
        case removedOrRenamed
        case existingFile
        case existingDirectory
        case missingOrUnknown
    }

    internal static func shouldReportEvent(
        _ eventPath: String,
        underRoot root: String,
        excludedDirs: Set<String>,
        disposition: EventDisposition,
        includeDirectoryEvents: Bool = false
    ) -> Bool {
        if isPathExcluded(eventPath, underRoot: root, excludedDirs: excludedDirs) {
            return false
        }

        switch disposition {
        case .removedOrRenamed, .existingFile:
            return true
        case .existingDirectory:
            return includeDirectoryEvents
        case .missingOrUnknown:
            return false
        }
    }

    internal struct PendingPathBatch {
        private var paths = Set<String>()

        mutating func formUnion(_ newPaths: [String]) {
            paths.formUnion(newPaths)
        }

        mutating func drain() -> [String] {
            let result = Array(paths)
            paths.removeAll()
            return result
        }

        mutating func removeAll() {
            paths.removeAll()
        }
    }

    /// Enumerate every regular file at or under `directory`, skipping any
    /// subtree whose directory name is in `excludedDirs` (mirroring the inotify
    /// backend's recursive-walk `skipDescendants` behavior).
    ///
    /// Both backends use this to recover events they could not observe
    /// individually: inotify when a nested tree is created atomically (the
    /// deeper `IN_CREATE`s land before the watch on the parent exists), and
    /// FSEvents / inotify on queue overflow, when the kernel drops the batch and
    /// asks for a rescan. The walked file paths are re-enqueued through each
    /// backend's normal pending/debounce/onChange path so downstream consumers
    /// see the changes instead of silently losing them.
    internal static func enumerateFiles(
        under directory: String,
        excludedDirs: Set<String>
    ) -> [String] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: directory),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return [] }

        var files: [String] = []
        for case let url as URL in enumerator {
            if excludedDirs.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey])
            if resourceValues?.isDirectory == true {
                continue
            }
            files.append(url.path)
        }
        return files
    }

    public var onChange: (([String]) -> Void)? {
        get { backend.onChange }
        set { backend.onChange = newValue }
    }

    private let backend: FileSystemWatcherBackend

    /// One directory, inside the excluded set, that the backend must still
    /// observe for delivery evidence.
    ///
    /// A liveness probe writes into the product's own state directory, which
    /// is excluded from change semantics on purpose. On macOS that costs
    /// nothing: FSEvents watches the root recursively and `rawEventBatches`
    /// counts before the exclusion filter, so the write is observed. On Linux
    /// the exclusion is structural — the recursive walk calls
    /// `skipDescendants` and never places a watch inside an excluded
    /// directory — so a probe written there could never be observed and every
    /// healthy session would read as stalled.
    ///
    /// Naming the directory here places one non-recursive watch on it. It
    /// widens delivery evidence only: excluded paths still never reach the
    /// change filter, so a probe write can never look like an instruction
    /// edit.
    public init(
        path: String,
        excludedDirs: Set<String> = FileSystemWatcher.defaultExcludedDirs,
        debounceInterval: TimeInterval = 0.5,
        livenessProbeDirectory: String? = nil,
        includeDirectoryEvents: Bool = false
    ) {
        #if canImport(Darwin)
        // FSEvents needs no extra watch: the root stream already reports the
        // path, and the raw counter runs before the filter.
        _ = livenessProbeDirectory
        self.backend = FSEventsFileSystemWatcher(
            path: path,
            excludedDirs: excludedDirs,
            debounceInterval: debounceInterval,
            includeDirectoryEvents: includeDirectoryEvents
        )
        #elseif canImport(Glibc)
        self.backend = InotifyFileSystemWatcher(
            path: path,
            excludedDirs: excludedDirs,
            debounceInterval: debounceInterval,
            livenessProbeDirectory: livenessProbeDirectory,
            includeDirectoryEvents: includeDirectoryEvents
        )
        #else
        _ = livenessProbeDirectory
        _ = includeDirectoryEvents
        self.backend = NoopFileSystemWatcher()
        #endif
    }

    /// Build the facade around an in-process backend. Production callers use
    /// the platform-selected initializer above; this seam lets owners of the
    /// watcher lifecycle test it without attaching an OS event stream.
    internal init(backend: FileSystemWatcherBackend) {
        self.backend = backend
    }

    /// A watcher whose changes `events` reports instead of the OS. Consumers'
    /// tests drive their real `onChange` wiring through it; OS delivery is
    /// covered once, end to end, in the backend suite.
    public convenience init(events: ManualFileSystemEvents) {
        self.init(backend: events)
    }

    deinit {
        stop()
    }

    public func start() { backend.start() }
    public func stop() { backend.stop() }

    /// Whether `start()` attached a watch. See the backend protocol for why
    /// this is reported rather than inferred from the absence of events.
    public var isWatching: Bool { backend.isWatching }

    /// Raw event batches delivered so far, before filtering. See the backend
    /// protocol: this is what makes a liveness probe possible.
    public var rawEventBatches: UInt64 { backend.rawEventBatches }

    /// Arm delivery evidence for one named file. See the backend protocol.
    public func armDeliveryProbe(_ probe: FileSystemDeliveryProbe) {
        backend.armDeliveryProbe(probe)
    }

    /// Disarm it, whatever the verdict was.
    public func disarmDeliveryProbe() { backend.disarmDeliveryProbe() }
}

// MARK: - Manual backend (caller-reported events)

// `@unchecked Sendable`: every field is read and written on `queue`, which
// also runs delivery, so `stop()` returns only after an in-flight `onChange`
// has finished, as the OS backends guarantee.

/// An event source the owner drives. A busy Mac's file-event service can hold
/// one write's event for over a minute, so a test that needs a specific change
/// reports it here rather than waiting on the OS.
public final class ManualFileSystemEvents: FileSystemWatcherBackend, @unchecked Sendable {
    private let queueKey = DispatchSpecificKey<Void>()
    private let queue = DispatchQueue(label: "com.burin.code.fswatcher.manual")
    private var watching = false
    private var handler: (([String]) -> Void)?

    public init() {
        queue.setSpecific(key: queueKey, value: Void())
    }

    /// Deliver `paths` to the watcher's `onChange`, as one batch, if it is
    /// started. A stopped watcher reports nothing, like an OS stream.
    public func report(_ paths: [String]) {
        syncOnQueue {
            guard watching else { return }
            handler?(paths)
        }
    }

    var onChange: (([String]) -> Void)? {
        get {
            var current: (([String]) -> Void)?
            syncOnQueue { current = handler }
            return current
        }
        set {
            syncOnQueue { handler = newValue }
        }
    }

    var isWatching: Bool {
        var current = false
        syncOnQueue { current = watching }
        return current
    }

    var rawEventBatches: UInt64 { 0 }
    func start() { syncOnQueue { watching = true } }
    func stop() { syncOnQueue { watching = false } }

    /// Runs inline when already on `queue`, so `onChange` may stop its watcher.
    private func syncOnQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            body()
        } else {
            queue.sync(execute: body)
        }
    }
    func armDeliveryProbe(_ probe: FileSystemDeliveryProbe) {}
    func disarmDeliveryProbe() {}
}

// MARK: - Noop backend (last-resort fallback)

internal final class NoopFileSystemWatcher: FileSystemWatcherBackend {
    var onChange: (([String]) -> Void)?
    func start() {}
    func stop() {}
    /// Never watches anything, and says so rather than looking like a live
    /// watcher over a quiet directory.
    var isWatching: Bool { false }
    /// Never delivers anything either, so a liveness probe against this
    /// backend correctly never succeeds.
    var rawEventBatches: UInt64 { 0 }
    func armDeliveryProbe(_ probe: FileSystemDeliveryProbe) {}
    func disarmDeliveryProbe() {}
}
