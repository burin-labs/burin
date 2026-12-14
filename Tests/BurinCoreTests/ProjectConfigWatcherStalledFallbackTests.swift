//
//  ProjectConfigWatcherStalledFallbackTests.swift
//  BurinCoreTests
//
//  The stalled fallback and the stop contract, split out of
//  `ProjectConfigWatcherTests.swift` to keep each file within the length rule.
//  What a turn stats when the watcher cannot report and discovery has not
//  named a set, and what a stop is allowed to wait for.
//

import XCTest
@testable import BurinCore

/// The stalled fallback: what a turn stats when the watcher cannot report and
/// discovery has not named a set.
final class ProjectConfigWatcherStalledFallbackTests: XCTestCase {

    /// The delayed contract, stated and measured rather than asserted in prose.
    ///
    /// A nested `sub/AGENTS.md` is not found by the per-turn read: enumerating
    /// every depth is the subtree walk bc#5379 removed, and this watcher exists
    /// to keep it removed. It is found by rediscovery, which the stalled
    /// recheck timer runs before it probes. So the invalidation window for a
    /// nested file is the recheck interval, not the session.
    ///
    /// The interval is injectable for exactly this test. Without that, the
    /// contract could only be restated in a comment, and a reviewer would be
    /// right to distrust it.
    /// The contract, not a defect: while discovery is stalled a nested file
    /// created mid-session is picked up within one recheck period rather than
    /// on the turn that created it. Both halves are asserted here, because
    /// only the pair distinguishes a bounded window from a file never found.
    /// Stated in the watcher's header comment and in the session surfaces
    /// design document; bc#9023 owns telling a person about the window.
    func testANestedFileIsFoundByTheRecheckNotThePerTurnRead() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory
            .appendingPathComponent("burin-config-nested-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // A resolver that reports whatever nested files exist when it is asked,
        // which is what discovery does. It answers nothing on the first call,
        // so the watcher starts with no nested path adopted.
        let nested = root.appendingPathComponent("sub/AGENTS.md")
        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in
                FileManager.default.fileExists(atPath: nested.path) ? [nested.path] : nil
            },
            recheckInterval: 1.0,
            livenessBound: 0.05,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        // Discovery must seed the initial empty set before the edit, or its
        // first baseline can absorb the file this test expects a recheck to find.
        let stalled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                watcher.watchHealth != .live && !watcher.statedInstructionSources.isEmpty
            },
            object: nil
        )
        wait(for: [stalled], timeout: 30.0)
        defer { watcher.stop() }

        try fm.createDirectory(
            at: nested.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "one".write(to: nested, atomically: true, encoding: .utf8)
        let beforeRecheck = watcher.currentSeq()

        // The recheck rediscovers, adopts the nested path, and the turn after
        // that reports the edit. This is the bound, and it is the contract.
        let adopted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.currentSeq() > beforeRecheck },
            object: nil
        )
        wait(for: [adopted], timeout: 60.0)
        XCTAssertGreaterThan(
            watcher.currentSeq(),
            beforeRecheck,
            "a nested instruction file must be adopted by the recheck"
        )

        // Negative control: once adopted and quiet, the token stops moving, so
        // this cannot be satisfied by a counter that climbs on every read.
        let quiet = watcher.currentSeq()
        XCTAssertEqual(watcher.currentSeq(), quiet, "an unchanged tree must not bump the token")
    }

    /// A rule file CREATED during a stalled window is stat'd on the turn after
    /// it appears.
    ///
    /// `.cursor/rules` is the one supported location that is a directory
    /// rather than a fixed name, so it has to be enumerated. The seeded set
    /// was a snapshot taken once, which meant a rule file added later was
    /// never in the list and no stalled turn ever looked at it. Fixed names
    /// never had this problem, because the fallback stats paths that do not
    /// exist yet.
    func testStalledFallbackSeesARuleFileCreatedAfterSeeding() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory
            .appendingPathComponent("burin-config-rulesdir-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Discovery unavailable, so the fallback owns the set, and the rules
        // directory does not exist yet when it is seeded.
        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in nil },
            livenessBound: 0.05,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        let stalled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.watchHealth != .live },
            object: nil
        )
        wait(for: [stalled], timeout: 30.0)
        defer { watcher.stop() }
        _ = watcher.currentSeq()

        let rule = root.appendingPathComponent(".cursor/rules/team.mdc")
        try fm.createDirectory(
            at: rule.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "one".write(to: rule, atomically: true, encoding: .utf8)
        let afterCreate = watcher.currentSeq()

        try "one-two-three".write(to: rule, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(
            watcher.currentSeq(),
            afterCreate,
            "a rule file created after seeding must still be stat'd while stalled"
        )

        // Negative control, or the assertion above is satisfied by a counter
        // that climbs on every read.
        let quiet = watcher.currentSeq()
        XCTAssertEqual(
            watcher.currentSeq(),
            quiet,
            "an unchanged tree must not bump the token"
        )
    }

    /// `stop()` means stopped: a probe parked in its bounded wait must not
    /// publish a verdict or re-arm the recheck timer after teardown.
    ///
    /// Without the barrier the probe woke after the session ended, mutated the
    /// watcher's health, and could reschedule work for a run that was over.
    func testStopDoesNotLetAParkedProbePublishAfterTeardown() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory
            .appendingPathComponent("burin-config-stop-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // A silent daemon, so the probe is in its bounded wait when stop lands.
        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in nil },
            livenessBound: 15,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        let healthBefore = watcher.watchHealth
        watcher.stop()

        // stop() joins the probe queue, so by the time it returns the probe has
        // either finished or been told not to publish. Health cannot move, and
        // the probe file cannot survive.
        XCTAssertEqual(
            watcher.watchHealth,
            healthBefore,
            "a stopped watcher must not publish a verdict reached after teardown"
        )
        let probeFile = root.appendingPathComponent(".burin/watch-probe")
        XCTAssertFalse(
            fm.fileExists(atPath: probeFile.path),
            "the probe file must not outlive stop()"
        )
    }

    /// A stop is a control event, so it returns without waiting out the
    /// liveness bound.
    ///
    /// `stop()` joins the probe queue, and the runner calls it from the defer
    /// on every run exit. With the probe's wait reading nothing but the clock,
    /// aborting a run while the first probe was parked held the run open for
    /// the full fifteen-second bound.
    ///
    /// The liveness source is the rendezvous, not a sleep: the probe calls it
    /// once it is past the attach guard and inside the wait, so waiting on
    /// that signal before stopping makes the parked state certain rather than
    /// likely. An earlier version of this test stopped immediately after
    /// `start()` and passed in 27 ms with the fix deleted, because the probe
    /// had not reached its wait yet. A falsifier whose coverage depends on
    /// timing is not a falsifier.
    func testStopReturnsWithoutWaitingOutTheLivenessBound() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory
            .appendingPathComponent("burin-config-stopfast-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // A source that never moves, so the probe can only leave its wait by
        // the bound or by the stop. It signals on every read; the first read
        // is the one that proves the wait has been entered.
        let probeIsWaiting = DispatchSemaphore(value: 0)
        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: {
                probeIsWaiting.signal()
                return 0
            },
            sourceResolver: { _ in nil },
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        XCTAssertEqual(
            probeIsWaiting.wait(timeout: .now() + 5),
            .success,
            "the probe never started, so this case would prove nothing about stopping it"
        )

        let started = Date()
        watcher.stop()
        let elapsed = Date().timeIntervalSince(started)

        // One poll interval, not the fifteen-second bound. Generous enough to
        // survive a loaded machine and far short of the bound it replaces.
        XCTAssertLessThan(
            elapsed,
            5,
            "stop() waited \(elapsed)s; a stop may not wait out the liveness bound"
        )
        // The guarantee the join exists for still holds at the shorter wait.
        let probeFile = root.appendingPathComponent(".burin/watch-probe")
        XCTAssertFalse(
            fm.fileExists(atPath: probeFile.path),
            "the probe file must not outlive stop()"
        )
    }

    /// A resolver that cannot answer must not leave the stalled turn statting
    /// nothing.
    ///
    /// Before the first successful discovery the adopted set is empty, so a
    /// failed first discovery meant an AGENTS.md edit was missed for as long
    /// as the resolver stayed down — the stalled fallback existed and had
    /// no paths to read.
    func testAStalledTurnNoticesAnEditWhenDiscoveryNeverSucceeded() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-noresolve-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // The resolver is down for the whole test, so nothing is ever adopted
        // from it.
        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in nil },
            livenessBound: 0.05,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        defer { watcher.stop() }

        let stalled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.watchHealth != .live },
            object: nil
        )
        wait(for: [stalled], timeout: 30.0)

        let before = watcher.currentSeq()
        try "rules".write(
            to: root.appendingPathComponent("AGENTS.md"),
            atomically: true,
            encoding: .utf8
        )
        let moved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.currentSeq() != before },
            object: nil
        )
        wait(for: [moved], timeout: 30.0)
    }

    /// Every supported instruction name, not a hand-picked few.
    ///
    /// The fallback used to seed three root names, so a project whose
    /// instruction file arrived later under another supported name — here
    /// `.github/copilot-instructions.md` — never moved the sequence while
    /// stalled, even though an event for that same file would have been
    /// recognized. One registry now feeds both.
    func testAStalledTurnNoticesASupportedFileTheHandListWouldHaveMissed() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-registry-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in nil },
            livenessBound: 0.05,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        defer { watcher.stop() }

        let stalled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.watchHealth != .live },
            object: nil
        )
        wait(for: [stalled], timeout: 30.0)

        let before = watcher.currentSeq()
        let github = root.appendingPathComponent(".github", isDirectory: true)
        try fm.createDirectory(at: github, withIntermediateDirectories: true)
        try "rules".write(
            to: github.appendingPathComponent("copilot-instructions.md"),
            atomically: true,
            encoding: .utf8
        )
        let moved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.currentSeq() != before },
            object: nil
        )
        wait(for: [moved], timeout: 30.0)
    }

    /// A resolver that answers with an empty list is not a project with no
    /// instruction files; it is an answer the fallback cannot use.
    func testAnEmptyDiscoveryAnswerStillLeavesSomethingToStat() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-empty-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in [] },
            livenessBound: 0.05,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        defer { watcher.stop() }

        let stalled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.watchHealth != .live },
            object: nil
        )
        wait(for: [stalled], timeout: 30.0)

        let before = watcher.currentSeq()
        try "rules".write(
            to: root.appendingPathComponent("AGENTS.md"),
            atomically: true,
            encoding: .utf8
        )
        let moved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.currentSeq() != before },
            object: nil
        )
        wait(for: [moved], timeout: 30.0)
    }

    /// A same-size rewrite that keeps the old modification time still moves the
    /// sequence while stalled.
    ///
    /// Size and mtime alone read this as unchanged, which is what a filesystem
    /// with coarse timestamps produces for a quick same-length edit (bc#9890).
    /// Restoring the original timestamp makes that collision deterministic here
    /// on every host instead of depending on clock granularity.
    func testAStalledTurnNoticesASameSizeRewriteThatKeepsItsTimestamp() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-samestamp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let agents = root.appendingPathComponent("AGENTS.md")
        try "use tabs".write(to: agents, atomically: true, encoding: .utf8)
        // A whole-second stamp survives the Date round trip exactly; a native
        // nanosecond one may not, which would make the collision below flaky.
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: agents.path)

        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in nil },
            livenessBound: 0.05,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        defer { watcher.stop() }
        let stalled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.watchHealth != .live },
            object: nil
        )
        wait(for: [stalled], timeout: 30.0)

        let settled = watcher.currentSeq()
        XCTAssertEqual(watcher.currentSeq(), settled, "an untouched file must not move the sequence")

        try "use spcs".write(to: agents, atomically: false, encoding: .utf8)
        try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: agents.path)
        XCTAssertEqual(
            try fm.attributesOfItem(atPath: agents.path)[.modificationDate] as? Date,
            stamp,
            "the fixture must reproduce the timestamp collision it is about"
        )

        XCTAssertGreaterThan(
            watcher.currentSeq(),
            settled,
            "a same-size rewrite with an unchanged timestamp must still be noticed"
        )
    }
}
