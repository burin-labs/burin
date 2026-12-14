//
//  InotifyFileSystemWatcherTests.swift
//  BurinCoreTests
//
//  Linux-only regression coverage for InotifyFileSystemWatcher's handling of
//  directory renames within the watched tree. inotify is not recursive and
//  keeps a moved directory's child watch descriptors valid across a
//  same-filesystem rename, so the watcher must prefix-rewrite the cached watch
//  paths for the moved subtree. Before that fix, a file change inside a moved
//  subdirectory was reported under its stale pre-move path.
//
//  The whole file compiles only where inotify exists (canImport(Glibc)); on
//  macOS the FileSystemWatcher façade uses FSEvents and this is a no-op.
//

#if canImport(Glibc)

import Foundation
import XCTest
@testable import BurinCore

private final class PathCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []

    func append(_ batch: [String]) {
        lock.lock()
        defer { lock.unlock() }
        paths.append(contentsOf: batch)
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }
}

final class InotifyFileSystemWatcherTests: XCTestCase {

    private var root: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = NSTemporaryDirectory() + "burin-inotify-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
        super.tearDown()
    }

    /// Block for one move-pairing grace window.
    ///
    /// This wait is on the watcher's own `movePairGraceSeconds` deadline — an
    /// internal timer with no observable event to subscribe to — not on how
    /// fast the machine happens to be, which is why it is a sleep and why it
    /// reads the constant instead of restating it. Doubled for margin.
    private func waitOneMoveGraceWindow() throws {
        Thread.sleep(forTimeInterval: InotifyFileSystemWatcher.movePairGraceSeconds * 2)
    }

    /// Write `sentinel` — a path that is watched and not excluded — and block
    /// until the watcher reports it.
    ///
    /// This is the barrier that makes the "no event was produced" assertions
    /// below mean something. inotify queues a watch's events in order and the
    /// drain loop consumes them in order, so once the sentinel (written last)
    /// has been delivered, an event for the path written *before* it would
    /// already have been delivered had the watcher produced one.
    ///
    /// The fixed sleep this replaces made those assertions unfalsifiable in
    /// two directions: on a loaded machine it passed merely because nothing
    /// had arrived yet, and it went on passing if the watcher stopped emitting
    /// events entirely. Waiting on a positive control fails in both cases.
    private func expectSentinelFlush(_ sentinel: String, _ seen: XCTestExpectation) throws {
        try "sentinel".write(toFile: sentinel, atomically: true, encoding: .utf8)
        wait(for: [seen], timeout: 10.0)
    }

    /// Renaming a directory that contains a subdirectory must keep child file
    /// events reported under the *new* path, not the stale pre-rename path.
    func testDirectoryRenameRemapsChildWatchPaths() throws {
        let oldDir = (root as NSString).appendingPathComponent("alpha")
        let oldChild = (oldDir as NSString).appendingPathComponent("child")
        try FileManager.default.createDirectory(atPath: oldChild, withIntermediateDirectories: true)

        let collector = PathCollector()
        let received = expectation(description: "file change inside moved subtree reported")

        let newDir = (root as NSString).appendingPathComponent("beta")
        let newChild = (newDir as NSString).appendingPathComponent("child")
        let expectedFile = (newChild as NSString).appendingPathComponent("note.txt")
        let staleFile = ((oldDir as NSString).appendingPathComponent("child") as NSString)
            .appendingPathComponent("note.txt")

        let watcher = FileSystemWatcher(path: root, debounceInterval: 0.1)
        watcher.onChange = { paths in
            collector.append(paths)
            if paths.contains(expectedFile) {
                received.fulfill()
            }
        }
        watcher.start()
        defer { watcher.stop() }

        // No warm-up wait needed: `FileSystemWatcher.start()` hops through
        // `queue.sync`, so every initial watch is installed synchronously
        // before `start()` returns. And no wait is needed between the rename
        // and the child write below: both are synchronous syscalls on this
        // thread, so the kernel enqueues IN_MOVED_FROM/IN_MOVED_TO for this
        // fd strictly before the write's IN_CLOSE_WRITE event; the watcher's
        // single-threaded drain loop processes that fd's queue in order, so
        // the subtree remap always lands before the write event is handled.
        // Verified with 50 back-to-back runs on a Linux host (no flakes).

        // Rename the directory that contains the watched subdirectory. inotify
        // emits IN_MOVED_FROM/IN_MOVED_TO in the root watch only; the child's
        // watch descriptor survives but its cached path is now stale.
        try FileManager.default.moveItem(atPath: oldDir, toPath: newDir)

        try "hello".write(toFile: expectedFile, atomically: true, encoding: .utf8)

        wait(for: [received], timeout: 10.0)

        let seen = collector.snapshot()
        XCTAssertTrue(
            seen.contains(expectedFile),
            "expected a change under the renamed path \(expectedFile); saw \(seen)"
        )
        XCTAssertFalse(
            seen.contains(staleFile),
            "watcher reported a stale pre-rename path \(staleFile); saw \(seen)"
        )
    }

    func testRenameIntoExcludedDirectoryDropsDescendantWatches() throws {
        let oldDir = (root as NSString).appendingPathComponent("alpha")
        let oldChild = (oldDir as NSString).appendingPathComponent("child")
        try FileManager.default.createDirectory(atPath: oldChild, withIntermediateDirectories: true)

        let collector = PathCollector()
        let sentinel = (root as NSString).appendingPathComponent("sentinel.txt")
        let sentinelSeen = expectation(description: "sentinel write reported")
        let watcher = FileSystemWatcher(path: root, debounceInterval: 0.05)
        watcher.onChange = { paths in
            collector.append(paths)
            if paths.contains(sentinel) {
                sentinelSeen.fulfill()
            }
        }
        watcher.start()
        defer { watcher.stop() }

        let excludedDir = (root as NSString).appendingPathComponent("node_modules")
        let movedChild = (excludedDir as NSString).appendingPathComponent("child")
        let target = (movedChild as NSString).appendingPathComponent("note.txt")
        try FileManager.default.moveItem(atPath: oldDir, toPath: excludedDir)
        try waitOneMoveGraceWindow()
        try "ignored".write(toFile: target, atomically: true, encoding: .utf8)

        try expectSentinelFlush(sentinel, sentinelSeen)

        XCTAssertFalse(
            collector.snapshot().contains { $0.hasSuffix("/child/note.txt") },
            "a subtree renamed into an excluded directory must stop producing events"
        )
    }

    func testMoveOutExpiresDescendantWatches() throws {
        let oldDir = (root as NSString).appendingPathComponent("alpha")
        let oldChild = (oldDir as NSString).appendingPathComponent("child")
        try FileManager.default.createDirectory(atPath: oldChild, withIntermediateDirectories: true)

        let collector = PathCollector()
        let sentinel = (root as NSString).appendingPathComponent("sentinel.txt")
        let sentinelSeen = expectation(description: "sentinel write reported")
        let watcher = FileSystemWatcher(path: root, debounceInterval: 0.05)
        watcher.onChange = { paths in
            collector.append(paths)
            if paths.contains(sentinel) {
                sentinelSeen.fulfill()
            }
        }
        watcher.start()
        defer { watcher.stop() }

        let outside = NSTemporaryDirectory() + "burin-inotify-moved-out-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try FileManager.default.moveItem(atPath: oldDir, toPath: outside)
        try waitOneMoveGraceWindow()
        let target = (outside as NSString).appendingPathComponent("child/note.txt")
        try "outside".write(toFile: target, atomically: true, encoding: .utf8)

        try expectSentinelFlush(sentinel, sentinelSeen)

        XCTAssertFalse(
            collector.snapshot().contains { $0.hasSuffix("/child/note.txt") },
            "a subtree moved outside the root must stop producing events after grace expiry"
        )
    }

    /// Moving a populated subtree in from outside the watched root has no
    /// matching IN_MOVED_FROM and no pre-existing watches. The watcher must
    /// enumerate it after installing recursive watches so files changed before
    /// the IN_MOVED_TO handler ran are not silently lost.
    func testMovedInSubtreeReportsExistingFile() throws {
        let outside = root + "-outside"
        let outsideChild = (outside as NSString).appendingPathComponent("child")
        let outsideFile = (outsideChild as NSString).appendingPathComponent("existing.txt")
        try FileManager.default.createDirectory(atPath: outsideChild, withIntermediateDirectories: true)
        try "already here".write(toFile: outsideFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: outside) }

        let imported = (root as NSString).appendingPathComponent("imported")
        let expectedFile = ((imported as NSString).appendingPathComponent("child") as NSString)
            .appendingPathComponent("existing.txt")
        let collector = PathCollector()
        let received = expectation(description: "existing file in moved-in subtree reported")

        let watcher = FileSystemWatcher(path: root, debounceInterval: 0.1)
        watcher.onChange = { paths in
            collector.append(paths)
            if paths.contains(expectedFile) {
                received.fulfill()
            }
        }
        watcher.start()
        defer { watcher.stop() }

        try FileManager.default.moveItem(atPath: outside, toPath: imported)

        wait(for: [received], timeout: 10.0)
        XCTAssertTrue(
            collector.snapshot().contains(expectedFile),
            "expected moved-in existing file \(expectedFile); saw \(collector.snapshot())"
        )
    }

    /// Exercise repeated immediate rename-write sequences. This keeps pressure
    /// on the cookie pairing path without sleeps and verifies every surviving
    /// child watch is remapped before its file event is reported.
    func testRapidDirectoryRenamesKeepAllChildWatchPaths() throws {
        let renameCount = 24
        for index in 0..<renameCount {
            let child = ((root as NSString).appendingPathComponent("old-\(index)") as NSString)
                .appendingPathComponent("child")
            try FileManager.default.createDirectory(atPath: child, withIntermediateDirectories: true)
        }

        let expectedFiles = Set((0..<renameCount).map { index in
            (((root as NSString).appendingPathComponent("new-\(index)") as NSString)
                .appendingPathComponent("child") as NSString)
                .appendingPathComponent("note.txt")
        })
        let collector = PathCollector()
        let received = expectation(description: "all rapid rename writes reported")
        received.assertForOverFulfill = false

        let watcher = FileSystemWatcher(path: root, debounceInterval: 0.1)
        watcher.onChange = { paths in
            collector.append(paths)
            if expectedFiles.isSubset(of: Set(collector.snapshot())) {
                received.fulfill()
            }
        }
        watcher.start()
        defer { watcher.stop() }

        for index in 0..<renameCount {
            let oldDir = (root as NSString).appendingPathComponent("old-\(index)")
            let newDir = (root as NSString).appendingPathComponent("new-\(index)")
            try FileManager.default.moveItem(atPath: oldDir, toPath: newDir)
            let target = ((newDir as NSString).appendingPathComponent("child") as NSString)
                .appendingPathComponent("note.txt")
            try "\(index)".write(toFile: target, atomically: true, encoding: .utf8)
        }

        wait(for: [received], timeout: 10.0)
        let seen = Set(collector.snapshot())
        XCTAssertTrue(
            expectedFiles.isSubset(of: seen),
            "missing rapid rename paths: \(expectedFiles.subtracting(seen))"
        )
    }

    /// A nested directory tree created atomically after the watch starts
    /// (mkdir -p a/b/c, as `git checkout`, `tar -x`, and `pnpm install` do)
    /// materializes the deeper directories before the watch on `a` exists, so
    /// their IN_CREATEs never arrive. The watcher must recursively watch the new
    /// subtree AND enumerate its already-present files so a write under the
    /// deepest directory is still reported. Before the fix, only `a` received a
    /// (non-recursive) watch and the file under c was silently missed.
    func testRecursivelyCreatedSubtreeReportsNestedFile() throws {
        let collector = PathCollector()
        let received = expectation(description: "file inside atomically-created nested tree reported")

        let deepDir = (((root as NSString)
            .appendingPathComponent("a") as NSString)
            .appendingPathComponent("b") as NSString)
            .appendingPathComponent("c")
        let target = (deepDir as NSString).appendingPathComponent("nested.txt")

        let watcher = FileSystemWatcher(path: root, debounceInterval: 0.1)
        watcher.onChange = { paths in
            collector.append(paths)
            if paths.contains(where: { $0.hasSuffix("/a/b/c/nested.txt") }) {
                received.fulfill()
            }
        }
        watcher.start()
        defer { watcher.stop() }

        // Atomic nested creation: a, b, and c all exist before the watcher
        // drains the IN_CREATE for `a`, so b and c never emit their own
        // IN_CREATE. Whether the file write below lands before or after the
        // drain installs the recursive watches, it is recovered — the single
        // handleEvent for IN_CREATE(a) both installs the c watch and enumerates
        // the subtree's existing files, so one of the two paths always sees it.
        try FileManager.default.createDirectory(atPath: deepDir, withIntermediateDirectories: true)
        try "hello".write(toFile: target, atomically: true, encoding: .utf8)

        wait(for: [received], timeout: 10.0)

        XCTAssertTrue(
            collector.snapshot().contains(where: { $0.hasSuffix("/a/b/c/nested.txt") }),
            "expected a file inside an atomically-created nested tree to be reported; saw \(collector.snapshot())"
        )
    }

    /// Path-exclusion contract (shared with the FSEvents backend): excluded
    /// directory names are matched only as components *relative to the watched
    /// root*, never against the root's own ancestor components. A project that
    /// happens to live under a directory named like an excluded one (here
    /// `node_modules`) must still report ordinary files inside the tree. The old
    /// naive `path.components.contains(excludedDirs)` match dropped every event
    /// in this layout.
    func testRootUnderExcludedNamedAncestorStillReportsFiles() throws {
        let parent = (root as NSString).appendingPathComponent("node_modules")
        let nestedRoot = (parent as NSString).appendingPathComponent("project")
        try FileManager.default.createDirectory(atPath: nestedRoot, withIntermediateDirectories: true)
        let target = (nestedRoot as NSString).appendingPathComponent("main.swift")

        let collector = PathCollector()
        let seen = expectation(description: "file inside root nested under node_modules reported")

        let watcher = FileSystemWatcher(
            path: nestedRoot,
            excludedDirs: [".build", "node_modules", ".git"],
            debounceInterval: 0.1
        )
        watcher.onChange = { paths in
            collector.append(paths)
            if paths.contains(target) {
                seen.fulfill()
            }
        }
        watcher.start()
        defer { watcher.stop() }

        try "let main = 0".write(toFile: target, atomically: true, encoding: .utf8)
        wait(for: [seen], timeout: 10.0)

        XCTAssertTrue(
            collector.snapshot().contains(target),
            "expected a file inside a root nested under node_modules to be reported; saw \(collector.snapshot())"
        )
    }
}

#endif
