import Foundation
import XCTest
@testable import BurinCore

private final class FakeReminderRuleWatcher: ReminderRuleFileWatching {
    let path: String
    let excludedDirs: Set<String>
    let debounceInterval: TimeInterval
    var onChange: (([String]) -> Void)?
    private(set) var started = false
    private(set) var stopped = false

    init(path: String, excludedDirs: Set<String>, debounceInterval: TimeInterval) {
        self.path = path
        self.excludedDirs = excludedDirs
        self.debounceInterval = debounceInterval
    }

    func start() {
        started = true
    }

    func stop() {
        stopped = true
    }

    func trigger(paths: [String]) {
        onChange?(paths)
    }
}

private final class FakeReminderRuleWatcherFactory {
    private(set) var watchers: [FakeReminderRuleWatcher] = []

    func makeWatcher(
        path: String,
        excludedDirs: Set<String>,
        debounceInterval: TimeInterval
    ) -> ReminderRuleFileWatching {
        let watcher = FakeReminderRuleWatcher(
            path: path,
            excludedDirs: excludedDirs,
            debounceInterval: debounceInterval
        )
        watchers.append(watcher)
        return watcher
    }
}

final class ReminderRuleFileTests: XCTestCase {
    func testParseValidInlineMatchRule() throws {
        let result = ReminderRuleFile.parse(
            source: """
            [reminder]
            id = "commit-after-dangerous-edit"
            event = "FileEdited"
            match = { path_glob = ".env*" }
            body = "Review {{ event.path }} before committing."
            role_hint = "system"
            ttl = 1
            dedupe = "edit/secrets"
            propagate = "session"
            preserve = true
            tags = ["secrets"]
            """,
            path: "/repo/.burin/reminders/edit-secrets.toml"
        )
        guard case .success(let rule) = result else {
            XCTFail("valid reminder rule should parse")
            return
        }
        XCTAssertEqual(rule.id, "commit-after-dangerous-edit")
        XCTAssertEqual(rule.event, "FileEdited")
        XCTAssertEqual(rule.match.pathGlob, ".env*")
        XCTAssertEqual(rule.roleHint, .system)
        XCTAssertEqual(rule.ttlTurns, 1)
        XCTAssertEqual(rule.dedupeKey, "edit/secrets")
        XCTAssertEqual(rule.propagate, .session)
        XCTAssertTrue(rule.preserveOnCompact)
        XCTAssertEqual(rule.reminderTags, ["reminder_rule", "commit-after-dangerous-edit", "secrets"])
    }

    func testParseNestedMatchRuleAndEventAlias() throws {
        let result = ReminderRuleFile.parse(
            source: """
            [reminder]
            id = "idle-checkpoint"
            event = "session_idle"
            body = "Checkpoint before continuing."

            [reminder.match]
            after_seconds = 300
            """,
            path: "/repo/.burin/reminders/idle-checkpoint.toml"
        )
        guard case .success(let rule) = result else {
            XCTFail("valid nested match reminder rule should parse")
            return
        }
        XCTAssertEqual(rule.event, "SessionIdle")
        XCTAssertEqual(rule.match.afterSeconds, 300)
    }

    func testInvalidRuleReportsDiagnostic() throws {
        let result = ReminderRuleFile.parse(
            source: """
            [reminder]
            id = "bad"
            event = "SessionIdle"
            body = "bad threshold"

            [reminder.match]
            threshold_pct = 150
            """,
            path: "/repo/.burin/reminders/bad.toml"
        )
        guard case .failure(let diagnostic) = result else {
            XCTFail("invalid threshold should fail")
            return
        }
        XCTAssertTrue(diagnostic.message.contains("threshold_pct"))
    }

    func testStoreLoadsRulesAndDiagnostics() throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let remindersDir = root.appendingPathComponent(".burin/reminders", isDirectory: true)
        try FileManager.default.createDirectory(at: remindersDir, withIntermediateDirectories: true)
        try """
        [reminder]
        id = "valid"
        event = "PreToolUse"
        body = "valid rule"
        """.write(to: remindersDir.appendingPathComponent("valid.toml"), atomically: true, encoding: .utf8)
        try """
        [reminder]
        id = "invalid"
        event = "Nope"
        body = "invalid rule"
        """.write(to: remindersDir.appendingPathComponent("invalid.toml"), atomically: true, encoding: .utf8)

        let store = ReminderRuleStore(watchFileChanges: false)
        store.load(projectRoot: root.path)
        XCTAssertTrue(store.snapshot().rules.isEmpty, "rules wait until the folder is trusted")
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)
        let snapshot = store.snapshot()
        XCTAssertEqual(snapshot.rules.map(\.id), ["valid"])
        XCTAssertEqual(snapshot.diagnostics.count, 1)
        XCTAssertTrue(snapshot.diagnostics[0].message.contains("event"))
    }

    func testStoreReloadsWhenReminderFileChanges() throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let remindersDir = root.appendingPathComponent(".burin/reminders", isDirectory: true)
        try FileManager.default.createDirectory(at: remindersDir, withIntermediateDirectories: true)

        let watcherFactory = FakeReminderRuleWatcherFactory()
        let store = ReminderRuleStore(
            watchFileChanges: true,
            watchDebounceInterval: 60,
            watcherFactory: watcherFactory.makeWatcher
        )
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)
        store.load(projectRoot: root.path)
        XCTAssertTrue(store.snapshot().rules.isEmpty)
        let watcher = try XCTUnwrap(watcherFactory.watchers.first)
        XCTAssertEqual(watcher.path, root.path)
        XCTAssertEqual(watcher.debounceInterval, 60)
        XCTAssertTrue(watcher.started)
        XCTAssertFalse(watcher.excludedDirs.contains(".burin"))
        XCTAssertTrue(watcher.excludedDirs.contains(".git"))

        watcher.trigger(paths: [root.appendingPathComponent("README.md").path])
        XCTAssertTrue(store.snapshot().rules.isEmpty)

        let ruleURL = remindersDir.appendingPathComponent("reload.toml")
        try """
        [reminder]
        id = "reload"
        event = "PreToolUse"
        body = "reloaded"
        """.write(to: ruleURL, atomically: true, encoding: .utf8)

        watcher.trigger(paths: [ruleURL.path])
        XCTAssertEqual(store.snapshot().rules.map(\.id), ["reload"])
    }

    func testHooksEngineEvaluatesHostSidePreToolRule() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let remindersDir = root.appendingPathComponent(".burin/reminders", isDirectory: true)
        try FileManager.default.createDirectory(at: remindersDir, withIntermediateDirectories: true)
        try """
        [reminder]
        id = "pre-edit-secret"
        event = "PreToolUse"
        match = { tool_glob = "edit", path_glob = ".env*" }
        body = "You are about to edit {{ event.tool_input.path }}."
        role_hint = "system"
        ttl_turns = 1
        """.write(to: remindersDir.appendingPathComponent("pre-edit-secret.toml"), atomically: true, encoding: .utf8)

        let engine = HooksEngine(reminderRuleStore: ReminderRuleStore(watchFileChanges: false))
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)
        engine.loadHooks(projectRoot: root.path, workspaceTrust: .trusted)
        let response = await engine.execute(HookExecutionRequest(
            event: .preToolUse,
            toolName: "edit",
            candidatePaths: [".env.local"],
            payload: [
                "cwd": root.path,
                "tool_name": "edit",
                "tool_input": ["path": ".env.local"]
            ]
        ))

        XCTAssertEqual(response.reminders.count, 1)
        XCTAssertEqual(response.reminders[0].body, "You are about to edit .env.local.")
        XCTAssertEqual(response.reminders[0].roleHint, .system)
        XCTAssertEqual(response.reminders[0].ttlTurns, 1)
    }

    func testHooksEngineSurfacesRuleDiagnostics() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let remindersDir = root.appendingPathComponent(".burin/reminders", isDirectory: true)
        try FileManager.default.createDirectory(at: remindersDir, withIntermediateDirectories: true)
        try """
        [reminder]
        id = "bad"
        event = "SessionIdle"
        body = "bad"
        propagate = "everywhere"
        """.write(to: remindersDir.appendingPathComponent("bad.toml"), atomically: true, encoding: .utf8)

        let engine = HooksEngine(reminderRuleStore: ReminderRuleStore(watchFileChanges: false))
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)
        engine.loadHooks(projectRoot: root.path, workspaceTrust: .trusted)
        let response = await engine.execute(HookExecutionRequest(
            event: .sessionStart,
            payload: ["cwd": root.path]
        ))

        XCTAssertEqual(response.reminders.count, 1)
        XCTAssertTrue(response.reminders[0].body.contains(".burin/reminders/bad.toml"))
        XCTAssertTrue(response.reminders[0].body.contains("propagate"))
        XCTAssertEqual(response.reminders[0].roleHint, .developer)
    }

    private func makeProjectRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReminderRuleFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

}
