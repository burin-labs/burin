//
//  ProjectConfigWatcherTests.swift
//  BurinCoreTests
//
//  Coverage for the bc#5379 host-wiring follow-up: the IDE watches project
//  instruction files and bumps `project_config_seq` so a mid-session edit
//  re-walks the project rules on the next turn.
//

import XCTest
@testable import BurinCore

final class ProjectConfigWatcherTests: XCTestCase {
    // MARK: - Pure instruction-path matcher (mirrors the Rust `is_instruction_path`).

    func testMatchesRootAndNestedAgentInstructionFiles() {
        XCTAssertTrue(ProjectConfigWatcher.isInstructionPath("/proj/AGENTS.md"))
        XCTAssertTrue(ProjectConfigWatcher.isInstructionPath("/proj/CLAUDE.md"))
        XCTAssertTrue(ProjectConfigWatcher.isInstructionPath("/proj/sub/dir/AGENTS.md"))
        XCTAssertTrue(ProjectConfigWatcher.isInstructionPath("/proj/sub/dir/CLAUDE.md"))
        XCTAssertTrue(ProjectConfigWatcher.isInstructionPath("/proj/.cursorrules"))
    }

    func testMatchesCursorRuleFilesOnlyInPlace() {
        XCTAssertTrue(ProjectConfigWatcher.isInstructionPath("/proj/.cursor/rules/style.mdc"))
        // A .mdc outside .cursor/rules is not an instruction file.
        XCTAssertFalse(ProjectConfigWatcher.isInstructionPath("/proj/.cursor/style.mdc"))
        XCTAssertFalse(ProjectConfigWatcher.isInstructionPath("/proj/notes/style.mdc"))
    }

    func testIgnoresUnrelatedAndNoisyPaths() {
        XCTAssertFalse(ProjectConfigWatcher.isInstructionPath("/proj/src/main.swift"))
        XCTAssertFalse(ProjectConfigWatcher.isInstructionPath("/proj/README.md"))
        // Noisy .burin siblings never match (basename filter).
        XCTAssertFalse(ProjectConfigWatcher.isInstructionPath("/proj/.burin/conversations/a.ndjson"))
        XCTAssertFalse(ProjectConfigWatcher.isInstructionPath("/proj/.burin/events.sqlite"))
    }

    // MARK: - Injection default.

    func testPipelineInputDefaultsProjectConfigSeqToZeroWithoutWatcher() {
        // A runner that has not started a session has no watcher, so the field
        // is present and 0 — the session-stable (no-bump) value.
        let environment = MockAgentEnvironment(projectRoot: "/tmp/burin-config-seq-tests")
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(selectedModelId: "gpt-5.4-mini", selectedProvider: "openai"),
            environment: environment,
            delegate: MockAgentDelegate()
        )

        let value = runner.makePipelineInputValue(task: "hello", environment: environment)
        XCTAssertEqual(value.asDict?["project_config_seq"], .int(0))
    }

    // MARK: - Delivered batches bump the counter (no kernel involved).

    // The decision this type owns, driven through its own seam. Whether an
    // edit is eventually delivered belongs to the operating system and is
    // covered by the liveness test below; whether a delivered edit bumps the
    // token is tested here, and fails deterministically when it breaks.
    func testDeliveredInstructionPathBumpsSeqAndOtherPathsDoNot() {
        let watcher = ProjectConfigWatcher(projectRoot: "/proj")
        XCTAssertEqual(watcher.currentSeq(), 0)

        watcher.noteChangedPaths(["/proj/src/main.swift", "/proj/README.md"])
        XCTAssertEqual(watcher.currentSeq(), 0, "a batch with no instruction file must not bump")

        watcher.noteChangedPaths(["/proj/AGENTS.md"])
        XCTAssertEqual(watcher.currentSeq(), 1)

        watcher.noteChangedPaths(["/proj/src/main.swift", "/proj/sub/CLAUDE.md"])
        XCTAssertEqual(watcher.currentSeq(), 2, "an instruction file anywhere in the batch bumps")

        watcher.noteChangedPaths([])
        XCTAssertEqual(watcher.currentSeq(), 2, "an empty batch must not bump")
    }

    // MARK: - Liveness: the real FSEvents path delivers an instruction edit.

    // Kept end to end on purpose, and deliberately asserting delivery rather
    // than delivery within a deadline.
    //
    // The product requirement is that a mid-session instruction edit is
    // eventually observed, so the next turn re-walks the project rules.
    // Nothing requires it inside any particular number of seconds, and kernel
    // event delivery is not something this code can bound. Measured on a
    // project Mac mini, delivery of the first edit after the stream attaches
    // averaged 1.9s and reached 8.9s while the machine was idle; a developer
    // laptop averaged 0.27s. An earlier version of this test asserted ten
    // seconds and reddened the default branch twice from one runner: first on
    // attach warm-up, then, with the warm-up removed, on steady-state delivery
    // under load (bc#8811, bc#8859).
    //
    // So the wait below is a hang backstop, not a budget. If it ever fires,
    // the edit was not delivered at all, which is a real failure. Whether the
    // counter bumps for a delivered edit is the seam test above, and that one
    // is deterministic.
    /// Who ran this and what state the event daemon was in.
    ///
    /// bc#8875 was host state, not code: on one runner `fseventsd` was at 104%
    /// CPU with 6.8 GB resident of 16 GB and delivered nothing inside 120
    /// seconds, while the same test passed all day on the sibling host. That
    /// took an SSH session to establish after the fact. A miss is only
    /// interpretable next to the daemon's condition, so the failure carries it.
    ///
    /// It rides on the assertion message on purpose. CI runs
    /// `swift test --parallel`, which discards a passing test's stdout, so a
    /// `print` here reports nothing; the assertion message survives and also
    /// lands in the xunit output.
    static func hostDiagnostics() -> String {
        let env = ProcessInfo.processInfo.environment
        let runner = env["RUNNER_NAME"] ?? "local"
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/sh")
        probe.arguments = [
            "-c",
            "ps -o pid,%cpu,rss,etime -p $(pgrep -x fseventsd) 2>&1 | tail -1"
        ]
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError = pipe
        let health: String
        do {
            try probe.run()
            probe.waitUntilExit()
            health = String(
                data: pipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unreadable"
        } catch {
            health = "unreadable (\(error))"
        }
        return "runner=\(runner) fseventsd[pid %cpu rss etime]=\(health)"
    }

    // MARK: - Stalled delivery (bc#8875).

    /// The falsifier for the whole fix, and it needs no kernel cooperation.
    ///
    /// The in-process backend attaches but delivers nothing, matching a
    /// stalled daemon without allowing a live kernel backend to report edits.
    ///
    /// What must then be true is the product behaviour, not the internals: an
    /// `AGENTS.md` edit is picked up on the next turn, and the person is told
    /// once.
    func testStalledWatcherPicksUpEditsAndSaysSoOnce() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-config-stall-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let instructions = root.appendingPathComponent("AGENTS.md")
        try "one".write(to: instructions, atomically: true, encoding: .utf8)

        // Attached, and answering nothing. That is the bc#8875 shape: the
        // stream is live, `isWatching` is true, and the daemon never reports
        // a thing. Held silent through the injected source rather than by
        // watching a missing directory, which FSEvents happily accepts and
        // then delivers on, so that fixture proved nothing.
        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in [instructions.path] },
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
        guard case .stalled(let reason) = watcher.watchHealth else {
            return XCTFail("a watcher that cannot attach must report itself stalled")
        }
        XCTAssertFalse(reason.isEmpty, "the stalled state must carry a reason for a person")

        // Said once, in plain words, then never again.
        let notice = watcher.takeStalledNotice()
        XCTAssertEqual(
            notice,
            "instruction-file watching stalled; checking files each turn. "
                + "A newly created nested instruction file may take up to "
                + "60 seconds to take effect."
        )
        XCTAssertNil(watcher.takeStalledNotice(), "the notice must not repeat every turn")
        XCTAssertNil(watcher.takeStalledNotice())
    }

    /// The notice must name the bound THIS watcher enforces, not the static
    /// default. A watcher constructed with a shorter recheck interval (as
    /// tests routinely do) would silently mis-state its own bound if the
    /// notice ever hard-coded `Self.recheckInterval` again.
    func testStalledNoticeNamesTheInstancesOwnRecheckInterval() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-config-stall-interval-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try "one".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)

        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in [root.appendingPathComponent("AGENTS.md").path] },
            recheckInterval: 5,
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

        let notice = watcher.takeStalledNotice()
        XCTAssertEqual(
            notice,
            "instruction-file watching stalled; checking files each turn. "
                + "A newly created nested instruction file may take up to "
                + "5 seconds to take effect.",
            "the notice must state the interval this watcher actually enforces, not the static default"
        )
    }

    /// The fallback itself: while stalled, a turn's read of the token notices
    /// an instruction edit that no event ever reported.
    ///
    /// Without this the stalled state would be a label on a watcher that
    /// still serves stale rules, which is the actual harm in bc#8875.
    func testStalledWatcherNoticesAnEditThroughThePerTurnRead() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory
            .appendingPathComponent("burin-config-stat-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }

        // The root exists and the watch attaches; the daemon is the thing
        // that is silent. The instruction file is written afterwards, so the
        // fallback is reading the filesystem at each turn rather than
        // replaying something captured at attach.
        let root = parent.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // The resolver names this project's instruction file; the watcher
        // stats what it is told, which is the whole point of the seam.
        let instructionsPath = root.appendingPathComponent("AGENTS.md").path
        let backend = ManualFileSystemEvents()
        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in [instructionsPath] },
            livenessBound: 0.05,
            watcherBackend: backend
        )
        watcher.start()
        let stalled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.watchHealth != .live },
            object: nil
        )
        wait(for: [stalled], timeout: 30.0)
        defer { watcher.stop() }

        let instructions = URL(fileURLWithPath: instructionsPath)
        try "one".write(to: instructions, atomically: true, encoding: .utf8)
        let afterCreate = watcher.currentSeq()
        XCTAssertGreaterThanOrEqual(
            afterCreate,
            1,
            "a stalled watcher must notice an instruction file appearing"
        )

        // An edit with different content and size, so the comparison cannot
        // pass on modification time alone on a coarse-grained filesystem.
        try "one-two-three".write(to: instructions, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(
            watcher.currentSeq(),
            afterCreate,
            "a stalled watcher must notice an instruction edit on the next turn"
        )

        // Negative control: a quiet turn must not bump, or "notices an edit"
        // would be satisfied by a counter that climbs on every read.
        let quiet = watcher.currentSeq()
        XCTAssertEqual(watcher.currentSeq(), quiet, "an unchanged tree must not bump the token")

        // And a file the rules never read must not bump it either.
        try "x".write(
            to: root.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(
            watcher.currentSeq(),
            quiet,
            "a non-instruction file must not bump the token"
        )
        XCTAssertTrue(backend.isWatching, "the silent backend must actually attach")
        backend.onChange?([root.appendingPathComponent("README.md").path])
        XCTAssertEqual(watcher.currentSeq(), quiet, "irrelevant delivery must not invalidate")
        // A delayed instruction event can legitimately move the token after
        // the per-turn read. The stalled fixture must not receive one silently.
        backend.onChange?([instructionsPath])
        XCTAssertGreaterThan(watcher.currentSeq(), quiet, "explicit delivery must remain wired")
    }

    /// `.burin/rules.md` is Burin's own product tier, and no event ever names
    /// it: the watch excludes `.burin` to avoid waking on that directory's hot
    /// per-conversation writes. The stalled fallback stats it directly, so an
    /// edit to it during a stalled session still moves the token.
    ///
    /// Without the path in the registry this test fails on the second
    /// assertion, which is the whole finding: the fallback seeded only the four
    /// portable spellings, so a mid-session edit to the product's own rules
    /// file was served stale for the rest of the session.
    func testStalledFallbackStatsTheBurinProductRulesTier() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory
            .appendingPathComponent("burin-config-burinrules-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Discovery is unavailable, so the fallback seeds the fixed-path
        // registry. That is the exact state the finding names.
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

        let rules = root.appendingPathComponent(".burin/rules.md")
        try fm.createDirectory(
            at: rules.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "one".write(to: rules, atomically: true, encoding: .utf8)
        let afterCreate = watcher.currentSeq()
        XCTAssertGreaterThanOrEqual(
            afterCreate,
            1,
            "a stalled watcher must notice the product rules file appearing"
        )

        try "one-two-three".write(to: rules, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(
            watcher.currentSeq(),
            afterCreate,
            "a stalled watcher must notice an edit to .burin/rules.md on the next turn"
        )

        // Negative control, or the two assertions above are satisfied by a
        // counter that climbs on every read.
        let quiet = watcher.currentSeq()
        XCTAssertEqual(
            watcher.currentSeq(),
            quiet,
            "an unchanged tree must not bump the token"
        )
    }

    /// The fallback must stat what the RESOLVER read, not a list this file
    /// maintains. A third review round found the hand-maintained list missing
    /// user-scope files outside the workspace; the answer is one owner, so
    /// the watcher adopts whatever set the resolver names, including paths
    /// that are nowhere near the project root.
    func testStalledFallbackStatsExactlyWhatTheResolverNamed() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory
            .appendingPathComponent("burin-config-resolver-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Two sources the project root cannot enumerate: a user-scope file
        // outside the workspace, and a file reached only through an `@path`
        // import. The watcher must stat both because the resolver named both.
        let userScope = parent.appendingPathComponent("home/.codex/AGENTS.md")
        let imported = parent.appendingPathComponent("shared/imported-rules.md")
        for file in [userScope, imported] {
            try fm.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try "one".write(to: file, atomically: true, encoding: .utf8)
        }
        let named = [userScope.path, imported.path]

        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { _ in named },
            livenessBound: 0.05,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        defer { watcher.stop() }
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                watcher.completedLivenessProbes >= 1 && watcher.statedInstructionSources == named
            },
            object: nil
        )
        wait(for: [ready], timeout: 60.0)

        for (label, file) in [("a user-scope file", userScope), ("an imported file", imported)] {
            let before = watcher.currentSeq()
            try "one-two-three-\(label.count)".write(to: file, atomically: true, encoding: .utf8)
            XCTAssertGreaterThan(
                watcher.currentSeq(),
                before,
                "a stalled watcher must notice an edit to \(label) the resolver named"
            )
        }

        // Control: a file the resolver did NOT name, sitting in the project
        // root with an instruction filename, must not bump. Otherwise
        // "stats what the resolver named" would be satisfied by stating
        // everything.
        let quiet = watcher.currentSeq()
        try "x".write(
            to: root.appendingPathComponent("AGENTS.md"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(
            watcher.currentSeq(),
            quiet,
            "the fallback must stat the resolver's set and nothing else"
        )
    }

    /// The stalled verdict can land BEFORE the first baseline: the liveness
    /// bound is 15 seconds and the resolver's own timeout is 30. An edit made
    /// in that window would otherwise be absorbed into the first baseline and
    /// read as unchanged for the rest of the session.
    func testAnEditWhileTheResolverIsStillAnsweringIsNotAbsorbed() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-config-slow-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let instructions = root.appendingPathComponent("AGENTS.md")
        try "one".write(to: instructions, atomically: true, encoding: .utf8)

        // The resolver answers only when this test says so, so the ordering
        // is driven rather than raced between two sleeps, and the test does
        // not depend on how fast the runner is. `NSEC_PER_SEC` is Darwin-only
        // and does not compile on Linux, which is how the sleeping version of
        // this test was caught.
        let answerNow = DispatchSemaphore(value: 0)
        let slowResolver: ProjectConfigWatcher.InstructionSourceResolver = { _ in
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    answerNow.wait()
                    continuation.resume()
                }
            }
            return [instructions.path]
        }
        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: slowResolver,
            livenessBound: 0.05,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        defer { watcher.stop() }
        let before = watcher.currentSeq()

        // The edit lands inside the window, while the watcher has no file set
        // at all and no event can report it.
        let stalled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.watchHealth != .live },
            object: nil
        )
        wait(for: [stalled], timeout: 30.0)
        XCTAssertTrue(
            watcher.statedInstructionSources.isEmpty,
            "the premise is a stalled watcher that has not been told its file set yet"
        )
        try "one-two-three".write(to: instructions, atomically: true, encoding: .utf8)

        // Only now does the resolver answer, so the first baseline is taken
        // strictly after the edit that must not be absorbed into it.
        answerNow.signal()

        let noticed = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.currentSeq() > before },
            object: nil
        )
        wait(for: [noticed], timeout: 30.0)
    }

    /// The liveness probe writes into the product's state directory, which
    /// every backend excludes from change semantics. A backend that also
    /// excludes it from DELIVERY would report every healthy session as
    /// stalled, which is what the Linux walk did until the probe directory
    /// was named to it. This asserts the naming, which is the part that is
    /// platform-independent; whether one inotify watch lands is Linux-only
    /// and is not exercised on this host.
    func testWatcherNamesTheProbeDirectoryAsAWatchedPath() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-config-probe-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let watcher = ProjectConfigWatcher(projectRoot: root.path)
        watcher.start()
        defer { watcher.stop() }

        var isDirectory: ObjCBool = false
        let probeDirectory = BurinGitignoreManager.projectBurinDirectory(projectRoot: root.path)
        XCTAssertTrue(
            fm.fileExists(atPath: probeDirectory, isDirectory: &isDirectory)
                && isDirectory.boolValue,
            "the probe directory must exist before the backend attaches, or a Linux watch on it cannot be placed"
        )
        XCTAssertTrue(
            FileSystemWatcher.defaultExcludedDirs.contains(
                URL(fileURLWithPath: probeDirectory).lastPathComponent
            ),
            "the probe directory is expected to be excluded from change semantics; that is why delivery has to be named separately"
        )
    }

    /// A healthy watcher must not report itself stalled, or the fallback
    /// would run for everyone and the notice would be noise.
    func testHealthyWatcherStaysLiveAndSaysNothing() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-config-live-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let watcher = ProjectConfigWatcher(projectRoot: root.path)
        watcher.start()
        defer { watcher.stop() }
        // Wait for the probe to reach a VERDICT, not for the health field to
        // read `.live`. The field is already live before the first probe
        // runs, so waiting on it passes with the probe wiring removed: this
        // test did exactly that on Linux until a negative control caught it.
        let verdict = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.completedLivenessProbes >= 1 },
            object: nil
        )
        wait(for: [verdict], timeout: 60.0)
        XCTAssertEqual(
            watcher.watchHealth,
            .live,
            "the probe reached a verdict and it was not live, so this backend did not observe its own write"
        )
        XCTAssertNil(watcher.takeStalledNotice(), "a live watcher has nothing to say")

        // The probe must leave nothing behind in the project.
        let probe = root.appendingPathComponent(".burin").appendingPathComponent("watch-probe")
        XCTAssertFalse(
            fm.fileExists(atPath: probe.path),
            "the liveness probe must clean up after itself"
        )
    }

    func testWatcherBumpsSeqWhenInstructionFileChanges() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-config-seq-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let watcher = ProjectConfigWatcher(projectRoot: root.path)
        watcher.start()
        defer { watcher.stop() }
        XCTAssertEqual(watcher.currentSeq(), 0)
        // A stream that never attached reports no events forever, which is
        // indistinguishable from a quiet directory. Ask, rather than reading
        // the silence as either.
        XCTAssertTrue(watcher.isWatching, "the watcher did not attach a watch")

        // One real instruction edit, written only after the watcher started so
        // nothing from fixture setup can satisfy it. A second edit would only
        // sample the same mechanism again, and sampling it twice is what made
        // this test fail on a slow host without telling anyone anything new.
        try "two".write(
            to: root.appendingPathComponent("AGENTS.md"),
            atomically: true,
            encoding: .utf8
        )
        let bumped = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.currentSeq() >= 1 },
            object: nil
        )
        wait(for: [bumped], timeout: 120.0)
        XCTAssertGreaterThanOrEqual(
            watcher.currentSeq(),
            1,
            "no event for a real instruction edit. \(ProjectConfigWatcherTests.hostDiagnostics())"
        )
    }

    /// An unrelated event must not stand in for this watcher's own write.
    ///
    /// The verdict used to accept any advance of the backend-wide batch
    /// counter. On a busy project something else bumps it within
    /// milliseconds, so a starved watcher read as live and left fallback
    /// while serving stale rules. This asserts both halves in one run: the
    /// counter DOES advance for the unrelated write, which is what the old
    /// rule would have accepted, and the probe stays undelivered anyway.
    func testAnUnrelatedEventIsNotEvidenceOfThisProbesDelivery() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-probe-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let watcher = FileSystemWatcher(path: root.path)
        watcher.start()
        defer { watcher.stop() }

        let probeName = "watch-probe"
        let probePath = root.appendingPathComponent(probeName).path
        let probe = FileSystemDeliveryProbe(path: probePath)
        watcher.armDeliveryProbe(probe)
        defer { watcher.disarmDeliveryProbe() }

        // A file of the SAME NAME elsewhere in the project. Production's
        // probe name is fixed, so a last-component match would accept this
        // and hand back the very false liveness this replaced.
        let decoy = root.appendingPathComponent("nested", isDirectory: true)
        try fm.createDirectory(at: decoy, withIntermediateDirectories: true)
        try "noise".write(
            to: decoy.appendingPathComponent(probeName),
            atomically: true,
            encoding: .utf8
        )
        let spoke = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in watcher.rawEventBatches > 0 },
            object: nil
        )
        wait(for: [spoke], timeout: 30.0)
        XCTAssertFalse(
            probe.isDelivered,
            "a same-named file elsewhere must not prove this watcher's own write was delivered"
        )

        // The probe's own file at its own path, and only now is delivery
        // proven.
        try "probe".write(to: URL(fileURLWithPath: probePath), atomically: true, encoding: .utf8)
        let delivered = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in probe.isDelivered },
            object: nil
        )
        wait(for: [delivered], timeout: 30.0)
    }

    /// The armed path must carry the spelling the backend delivers.
    ///
    /// macOS reaches the temporary directory through `/var`, a symlink to
    /// `/private/var`, and FSEvents reports the resolved form. Foundation's
    /// `resolvingSymlinksInPath` left the armed path as `/var`, measured, so
    /// the delivered path was never in the accepted set and EVERY healthy
    /// watcher read as stalled — a worse bug than the false liveness the
    /// full-path match was introduced to fix. This is that case, asserted
    /// directly rather than through a watcher's verdict.
    func testAnArmedPathAcceptsTheResolvedSpellingTheBackendDelivers() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("burin-symlink-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let armedPath = root.appendingPathComponent("watch-probe").path
        let probe = FileSystemDeliveryProbe(path: armedPath)

        // What the kernel will actually name, obtained the same way the
        // backend's event does: through the resolved directory.
        let resolvedRoot = root.resolvingSymlinksInPath().path
        let resolvedPath = (resolvedRoot as NSString).appendingPathComponent("watch-probe")

        XCTAssertTrue(
            probe.acceptedPaths.contains(armedPath),
            "the armed spelling must be accepted"
        )
        XCTAssertTrue(
            probe.acceptedPaths.contains(resolvedPath),
            "the resolved spelling the backend delivers must be accepted: \(probe.acceptedPaths)"
        )

        probe.markDelivered(deliveredPath: resolvedPath)
        XCTAssertTrue(probe.isDelivered, "delivery under the resolved spelling must count")

        // And still only this file.
        let other = FileSystemDeliveryProbe(path: armedPath)
        other.markDelivered(
            deliveredPath: (resolvedRoot as NSString)
                .appendingPathComponent("nested/watch-probe")
        )
        XCTAssertFalse(
            other.isDelivered,
            "a same-named file at another path must not count as delivery"
        )
    }
}
