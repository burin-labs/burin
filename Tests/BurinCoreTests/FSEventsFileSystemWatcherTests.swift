//
//  FSEventsFileSystemWatcherTests.swift
//  BurinCoreTests
//
//  Deterministic coverage for the contracts shared by the FSEvents callback:
//  root-relative excluded-directory filtering, file-vs-directory reporting, and
//  debounce-batch coalescing. One end-to-end test proves a real write reaches
//  `onChange`; consumers' tests drive their wiring through
//  `ManualFileSystemEvents` instead of the OS.
//

import Foundation
import XCTest
import XCTestReceipts
@testable import BurinCore

final class FSEventsFileSystemWatcherTests: XCTestCase, XCTestExecutionEvidenceProviding {
    var executionEvidence: [String: String] = [:]

#if canImport(Darwin)
    private final class WatcherOwner {
        var watcher: FSEventsFileSystemWatcher?
    }

    private final class DeinitProbe {
        private let onDeinit: () -> Void

        init(onDeinit: @escaping () -> Void) {
            self.onDeinit = onDeinit
        }

        deinit {
            onDeinit()
        }
    }
#endif

    private let root = "/tmp/burin-fsevents-test/project"
    private let excluded: Set<String> = [".build", "node_modules", ".git"]

    func testWritesUnderExcludedDirsAreNotReported() {
        XCTAssertFalse(shouldReport("/tmp/burin-fsevents-test/project/node_modules/foo.js"))
        XCTAssertFalse(shouldReport("/tmp/burin-fsevents-test/project/.build/bar.o"))
        XCTAssertTrue(shouldReport("/tmp/burin-fsevents-test/project/sentinel.txt"))
    }

    func testSiblingNamedDirIsReported() {
        XCTAssertTrue(shouldReport("/tmp/burin-fsevents-test/project/src/build/x.swift"))
    }

    func testRootUnderExcludedNamedAncestorStillReportsFiles() {
        let nestedRoot = "/tmp/burin-fsevents-test/node_modules/project"
        let nestedFile = "/tmp/burin-fsevents-test/node_modules/project/main.swift"

        XCTAssertTrue(shouldReport(nestedFile, root: nestedRoot))
    }

    func testDirectoryCreateFilteredFileCreateReported() {
        XCTAssertFalse(
            shouldReport(
                "/tmp/burin-fsevents-test/project/freshdir",
                disposition: .existingDirectory
            )
        )
        XCTAssertTrue(shouldReport("/tmp/burin-fsevents-test/project/freshfile.txt"))
    }

    func testRemovedAndRenamedEventsAreReportedWithoutFileExistence() {
        XCTAssertTrue(
            shouldReport(
                "/tmp/burin-fsevents-test/project/deleted.txt",
                disposition: .removedOrRenamed
            )
        )
        XCTAssertFalse(
            shouldReport(
                "/tmp/burin-fsevents-test/project/missing.txt",
                disposition: .missingOrUnknown
            )
        )
    }

    func testPendingPathBatchCoalescesUntilDrain() {
        var batch = FileSystemWatcher.PendingPathBatch()

        batch.formUnion([
            "/tmp/burin-fsevents-test/project/file-0.txt",
            "/tmp/burin-fsevents-test/project/file-1.txt"
        ])
        batch.formUnion([
            "/tmp/burin-fsevents-test/project/file-1.txt",
            "/tmp/burin-fsevents-test/project/file-2.txt"
        ])

        XCTAssertEqual(
            Set(batch.drain()),
            [
                "/tmp/burin-fsevents-test/project/file-0.txt",
                "/tmp/burin-fsevents-test/project/file-1.txt",
                "/tmp/burin-fsevents-test/project/file-2.txt"
            ]
        )
        XCTAssertTrue(batch.drain().isEmpty)
    }

    func testPendingPathBatchRemoveAllClearsWithoutDraining() {
        var batch = FileSystemWatcher.PendingPathBatch()
        batch.formUnion([
            "/tmp/burin-fsevents-test/project/a.txt",
            "/tmp/burin-fsevents-test/project/b.txt"
        ])

        // stopLocked() clears the batch this way so paths accumulated before
        // stop() do not survive to flush on the next start().
        batch.removeAll()

        XCTAssertTrue(batch.drain().isEmpty)
    }

#if canImport(Darwin)
    func testTimerCallbackCanReleaseLastExternalWatcherReference() {
        let owner = WatcherOwner()
        let released = expectation(description: "watcher deinitialized after callback")
        var probe: DeinitProbe? = DeinitProbe { released.fulfill() }
        var watcher: FSEventsFileSystemWatcher? = FSEventsFileSystemWatcher(
            path: root,
            excludedDirs: excluded,
            debounceInterval: 0.05
        )

        owner.watcher = watcher
        watcher?.onChange = { [weak owner, probe] _ in
            _ = probe
            owner?.watcher = nil
        }
        probe = nil
        watcher?.enqueueChanges([root + "/sentinel.txt"])
        watcher = nil

        wait(for: [released], timeout: 1.0)
    }
#endif

    // The overflow rescan (FSEvents MustScanSubDirs / dropped-event flags and
    // inotify IN_Q_OVERFLOW) recovers lost changes by walking the flagged
    // subtree and re-enqueuing its current files. This exercises that shared
    // walk directly: it is deterministic and cross-platform, unlike synthesizing
    // a real kernel-queue overflow.
    func testEnumerateFilesWalksSubtreeSkippingExcludedDirs() throws {
        let fileManager = FileManager.default
        let base = NSTemporaryDirectory() + "burin-enumerate-test-\(UUID().uuidString)"
        try fileManager.createDirectory(atPath: base + "/a/b/c", withIntermediateDirectories: true)
        try fileManager.createDirectory(atPath: base + "/node_modules/pkg", withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(atPath: base) }

        try "1".write(toFile: base + "/top.txt", atomically: true, encoding: .utf8)
        try "2".write(toFile: base + "/a/b/c/deep.txt", atomically: true, encoding: .utf8)
        try "3".write(toFile: base + "/node_modules/pkg/index.js", atomically: true, encoding: .utf8)

        let files = FileSystemWatcher.enumerateFiles(
            under: base,
            excludedDirs: [".build", "node_modules", ".git"]
        )

        XCTAssertTrue(files.contains { $0.hasSuffix("/top.txt") }, "saw \(files)")
        XCTAssertTrue(files.contains { $0.hasSuffix("/a/b/c/deep.txt") }, "saw \(files)")
        XCTAssertFalse(
            files.contains { $0.hasSuffix("index.js") },
            "files under an excluded directory must be skipped; saw \(files)"
        )
    }

    /// The one end-to-end check that the OS reaches `onChange`: a real watcher
    /// on a real directory reports a real write.
    func testARealWriteReachesOnChange() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("burin-delivery-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let watcher = FileSystemWatcher(path: dir.path, excludedDirs: [], debounceInterval: 0.05)
        let seen = MutexBox<[String]>(initialState: [])
        watcher.onChange = { paths in seen.withLock { $0.append(contentsOf: paths) } }
        watcher.start()
        defer { watcher.stop() }
        guard watcher.isWatching else {
            XCTFail("the watcher did not attach a watch")
            return
        }

        let firstWrite = dir.appendingPathComponent("written-1.txt")
        let delivery = FileSystemDeliveryProbe(path: firstWrite.path)
        watcher.armDeliveryProbe(delivery)
        defer { watcher.disarmDeliveryProbe() }

        let reported = { seen.withLock { $0.contains { ($0 as NSString).lastPathComponent.hasPrefix("written-") } } }
        var writes = 0
        var nextWrite = Date()
        let deadline = Date().addingTimeInterval(30)
        while !reported(), Date() < deadline {
            if Date() >= nextWrite {
                writes += 1
                nextWrite = Date().addingTimeInterval(2)
                try "write \(writes)".write(to: dir.appendingPathComponent("written-\(writes).txt"), atomically: false, encoding: .utf8)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let didReport = reported()
        let rawBatches = watcher.rawEventBatches
        executionEvidence = [
            "schema": "burin.fsevents-delivery.v1",
            "watcherAttached": String(watcher.isWatching),
            "successfulWrites": String(writes > 0),
            "writes": String(writes),
            "rawBatches": String(rawBatches),
            "reported": String(didReport),
            "firstWriteDelivered": String(delivery.isDelivered),
            "ownedDirectory": dir.path
        ]
        XCTAssertTrue(
            didReport,
            "no write was delivered in 30 s across \(writes) writes: " +
                "raw batches=\(rawBatches), first write delivered=\(delivery.isDelivered), " +
                "saw \(seen.withLock { $0 })"
        )
    }

    /// A consumer tears down state on `stop()`, so a manual source must not
    /// run `onChange` after it returns, as the OS backends guarantee.
    func testManualEventsStopWaitsForAnInFlightDelivery() {
        let events = ManualFileSystemEvents()
        let watcher = FileSystemWatcher(events: events)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = MutexBox<Bool>(initialState: false)
        watcher.onChange = { _ in
            entered.signal()
            release.wait()
            finished.withLock { $0 = true }
        }
        watcher.start()
        DispatchQueue.global().async { events.report(["/a"]) }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

        let stopped = DispatchSemaphore(value: 0)
        let finishedWhenStopped = MutexBox<Bool?>(initialState: nil)
        // The facade's stop() forwards here; the facade itself is not Sendable.
        DispatchQueue.global().async {
            events.stop()
            finishedWhenStopped.withLock { $0 = finished.withLock { $0 } }
            stopped.signal()
        }
        XCTAssertEqual(stopped.wait(timeout: .now() + 0.3), .timedOut, "stop() returned during a delivery")
        release.signal()
        XCTAssertEqual(stopped.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(finishedWhenStopped.withLock { $0 }, true)

        events.report(["/b"])
        XCTAssertFalse(watcher.isWatching)
    }

#if canImport(Darwin)
    /// The stream's HistoryDone sentinel names the watched root. Reported, it
    /// reads as "the whole root changed" and re-walks the file tree on every
    /// start. A real root change in the same batch is still reported.
    func testHistoryDoneSentinelIsNotReportedButARealRootChangeIs() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("burin-sentinel-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let watcher = FSEventsFileSystemWatcher(
            path: dir.path, excludedDirs: [], debounceInterval: 0.05, includeDirectoryEvents: true
        )
        let historyDone = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
        let rootCreated = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir)

        XCTAssertEqual(watcher.relevantPaths(in: [dir.path], flags: [historyDone]), [])
        XCTAssertEqual(watcher.relevantPaths(in: [dir.path], flags: [rootCreated]), [dir.path])
    }
#endif

    func testEnumerateFilesOnMissingDirectoryReturnsEmpty() {
        let files = FileSystemWatcher.enumerateFiles(
            under: "/tmp/burin-enumerate-test/does-not-exist-\(UUID().uuidString)",
            excludedDirs: []
        )
        XCTAssertTrue(files.isEmpty)
    }

    private func shouldReport(
        _ eventPath: String,
        root: String? = nil,
        disposition: FileSystemWatcher.EventDisposition = .existingFile
    ) -> Bool {
        FileSystemWatcher.shouldReportEvent(
            eventPath,
            underRoot: root ?? self.root,
            excludedDirs: excluded,
            disposition: disposition
        )
    }
}
