import XCTest
import AcceptanceSupport
import BurinCore

@MainActor
final class HooksServiceTests: XCTestCase {
    private var originalUserSettingsPath: String?
    private var tempUserSettingsPath: String!

    override func setUp() async throws {
        try await super.setUp()
        originalUserSettingsPath = ProcessInfo.processInfo.environment["BURIN_HOOKS_USER_SETTINGS_PATH"]
        let tempHome = NSTemporaryDirectory() + "burin-hooks-home-\(UUID().uuidString)"
        tempUserSettingsPath = (tempHome as NSString).appendingPathComponent(".burin/settings.json")
        setenv("BURIN_HOOKS_USER_SETTINGS_PATH", tempUserSettingsPath, 1)
        let userSettingsDirectory = (tempUserSettingsPath as NSString).deletingLastPathComponent
        try? FileManager.default.removeItem(atPath: userSettingsDirectory)
    }

    override func tearDown() async throws {
        if let originalUserSettingsPath {
            setenv("BURIN_HOOKS_USER_SETTINGS_PATH", originalUserSettingsPath, 1)
        } else {
            unsetenv("BURIN_HOOKS_USER_SETTINGS_PATH")
        }
        if let tempUserSettingsPath {
            let tempHome = (tempUserSettingsPath as NSString)
                .deletingLastPathComponent as NSString
            try? FileManager.default.removeItem(atPath: tempHome.deletingLastPathComponent)
        }
        try await super.tearDown()
    }

    func testLoadHooksFromProjectSettings() throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "PreToolUse": [
                  {
                    "matcher": "^edit$",
                    "filePattern": "Sources/**/*.swift",
                    "hooks": [
                      { "type": "command", "command": "echo pre" }
                    ]
                  }
                ],
                "SessionEnd": [
                  {
                    "hooks": [
                      { "type": "command", "command": "echo end" }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )

        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)

        XCTAssertEqual(engine.hooks.count, 2)
        let preToolHook = engine.hooks.first { $0.event == .preToolUse }
        let sessionEndHook = engine.hooks.first { $0.event == .sessionEnd }
        XCTAssertEqual(preToolHook?.matcher, "^edit$")
        XCTAssertEqual(preToolHook?.filePattern, "Sources/**/*.swift")
        XCTAssertEqual(preToolHook?.command.command, "echo pre")
        XCTAssertNotNil(sessionEndHook)
    }

    func testUntrustedWorkspaceSkipsProjectSettingsHooks() throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "SessionStart": [
                  {
                    "hooks": [
                      { "type": "command", "command": "echo project" }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )

        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .untrusted)

        XCTAssertTrue(engine.hooks.isEmpty)
    }

    func testLoadHooksMergesUserAndProjectSettings() throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "SessionStart": [
                  {
                    "hooks": [
                      { "type": "command", "command": "echo user" }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.userSettingsPath()
        )
        try writeSettings(
            """
            {
              "hooks": {
                "PreToolUse": [
                  {
                    "matcher": "^run$",
                    "hooks": [
                      { "type": "command", "command": "echo project" }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )

        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)

        XCTAssertEqual(engine.hooks.count, 2)
        XCTAssertEqual(Set(engine.hooks.map(\.source)), Set([.user, .project]))
    }

    func testExecuteMatchesToolRegexAndFileGlob() async throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "PreToolUse": [
                  {
                    "matcher": "^edit$",
                    "filePattern": "Sources/**/*.swift",
                    "hooks": [
                      { "type": "command", "command": "echo matched" }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )

        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)

        let matching = await engine.execute(
            HookExecutionRequest(
                event: .preToolUse,
                toolName: "edit",
                candidatePaths: ["Sources/App/main.swift"],
                payload: [:]
            )
        )
        XCTAssertEqual(matching.telemetry.matchedCount, 1)
        XCTAssertEqual(matching.telemetry.firedCount, 1)

        let nonMatching = await engine.execute(
            HookExecutionRequest(
                event: .preToolUse,
                toolName: "run",
                candidatePaths: ["Sources/App/main.swift"],
                payload: [:]
            )
        )
        XCTAssertEqual(nonMatching.telemetry.matchedCount, 0)
    }

    func testExitCodeTwoBlocksTheHook() async throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "PreToolUse": [
                  {
                    "hooks": [
                      { "type": "command", "command": "echo blocked-by-hook 1>&2; exit 2" }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )

        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)

        let response = await engine.execute(
            HookExecutionRequest(
                event: .preToolUse,
                toolName: "run",
                payload: [:]
            )
        )

        XCTAssertEqual(response.blockedMessage, "blocked-by-hook")
        XCTAssertEqual(response.telemetry.blockedCount, 1)
    }

    func testHookThatExitsWithoutReadingLargeStdinKeepsExecutionAlive() async throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "UserPromptSubmit": [
                  {
                    "hooks": [
                      { "type": "command", "command": "/usr/bin/true", "timeoutSeconds": 2 }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )
        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)

        let response = await engine.execute(
            HookExecutionRequest(
                event: .userPromptSubmit,
                payload: ["prompt": String(repeating: "x", count: 8 * 1024 * 1024)]
            )
        )

        XCTAssertNil(response.blockedMessage)
        XCTAssertTrue(response.warnings.isEmpty)
        XCTAssertEqual(response.telemetry.firedCount, 1)
    }

    func testUserPromptSubmitCapturesStdoutContext() async throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "UserPromptSubmit": [
                  {
                    "hooks": [
                      { "type": "command", "command": "echo extra guidance", "timeoutSeconds": 2 }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )
        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)
        let response = await engine.execute(
            HookExecutionRequest(
                event: .userPromptSubmit,
                payload: ["prompt": "Fix the test failure"]
            )
        )

        XCTAssertNil(response.blockedMessage)
        XCTAssertEqual(response.reminders.count, 1)
        XCTAssertEqual(response.reminders.first?.body, "extra guidance")
        XCTAssertTrue(response.reminders.first?.tags.contains("UserPromptSubmit") ?? false)
    }

    func testSessionStartCapturesStdoutContext() async throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "SessionStart": [
                  {
                    "hooks": [
                      { "type": "command", "command": "echo session bootstrap", "timeoutSeconds": 2 }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )
        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)
        let response = await engine.execute(
            HookExecutionRequest(
                event: .sessionStart,
                payload: ["model": "test-model"]
            )
        )

        XCTAssertEqual(response.reminders.count, 1)
        XCTAssertEqual(response.reminders.first?.body, "session bootstrap")
        XCTAssertTrue(response.reminders.first?.tags.contains("SessionStart") ?? false)
    }

    func testJSONEnvelopeWithDeprecatedAdditionalContextSurfacesWarning() async throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "UserPromptSubmit": [
                  {
                    "hooks": [
                      {
                        "type": "command",
                        "command": "\(jsonEscaped(stdoutHookCommand("{\"additionalContext\":\"legacy\"}")))",
                        "timeoutSeconds": 2
                      }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )
        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)

        let response = await engine.execute(
            HookExecutionRequest(
                event: .userPromptSubmit,
                payload: ["prompt": "Fix the test failure"]
            )
        )

        XCTAssertTrue(response.reminders.isEmpty)
        XCTAssertEqual(response.warnings.count, 1)
        XCTAssertTrue(response.warnings[0].contains("additionalContext"))
        XCTAssertTrue(response.warnings[0].contains("removed"))
    }

    func testJSONEnvelopeWithMalformedReminderEntrySurfacesWarning() async throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "UserPromptSubmit": [
                  {
                    "hooks": [
                      {
                        "type": "command",
                        "command": "\(jsonEscaped(stdoutHookCommand("{\"reminders\":[{\"ttl_turns\":\"soon\"}]}")))",
                        "timeoutSeconds": 2
                      }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )
        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)

        let response = await engine.execute(
            HookExecutionRequest(
                event: .userPromptSubmit,
                payload: ["prompt": "Fix the test failure"]
            )
        )

        XCTAssertTrue(response.reminders.isEmpty)
        XCTAssertEqual(response.warnings.count, 1)
        XCTAssertTrue(response.warnings[0].contains("invalid reminder envelope"))
        XCTAssertTrue(response.warnings[0].contains("body"))
    }

    func testJSONEnvelopeWithUnknownTopLevelKeySurfacesWarning() async throws {
        let projectRoot = try makeProjectRoot()
        try writeSettings(
            """
            {
              "hooks": {
                "UserPromptSubmit": [
                  {
                    "hooks": [
                      {
                        "type": "command",
                        "command": "\(jsonEscaped(stdoutHookCommand("{\"reminders\":[],\"context\":\"typo\"}")))",
                        "timeoutSeconds": 2
                      }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )
        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)

        let response = await engine.execute(
            HookExecutionRequest(
                event: .userPromptSubmit,
                payload: ["prompt": "Fix the test failure"]
            )
        )

        XCTAssertTrue(response.reminders.isEmpty)
        XCTAssertEqual(response.warnings.count, 1)
        XCTAssertTrue(response.warnings[0].contains("unknown reminder-envelope keys"))
        XCTAssertTrue(response.warnings[0].contains("context"))
    }

    func testJSONEnvelopeRejectsMoreThanEightReminders() async throws {
        let projectRoot = try makeProjectRoot()
        let reminderItems = (1...9).map { #"{"body":"item\#($0)"}"# }.joined(separator: ",")
        try writeSettings(
            """
            {
              "hooks": {
                "UserPromptSubmit": [
                  {
                    "hooks": [
                      {
                        "type": "command",
                        "command": "\(jsonEscaped(stdoutHookCommand("{\"reminders\":[\(reminderItems)]}")))",
                        "timeoutSeconds": 2
                      }
                    ]
                  }
                ]
              }
            }
            """,
            to: HooksEngine.projectSettingsPath(projectRoot: projectRoot)
        )
        let engine = HooksEngine()
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: .trusted)

        let response = await engine.execute(
            HookExecutionRequest(
                event: .userPromptSubmit,
                payload: ["prompt": "Fix the test failure"]
            )
        )

        XCTAssertTrue(response.reminders.isEmpty)
        XCTAssertEqual(response.warnings.count, 1)
        XCTAssertTrue(response.warnings[0].contains("maximum is 8"))
    }

    func testSaveHookWritesSettingsJson() throws {
        let projectRoot = try makeProjectRoot()
        let engine = HooksEngine()

        try engine.saveHook(
            projectRoot: projectRoot,
            scope: .project,
            event: .postToolUse,
            matcher: "^run$",
            filePattern: nil,
            command: "echo saved"
        )

        let contents = try String(
            contentsOfFile: HooksEngine.projectSettingsPath(projectRoot: projectRoot),
            encoding: .utf8
        )
        XCTAssertTrue(contents.contains("\"PostToolUse\""))
        XCTAssertTrue(contents.contains("^run$"))
        XCTAssertTrue(contents.contains("echo saved"))
    }

    /// The made-up home keeps its Burin folder, and then only the file, behind a link.
    func testSaveHookFollowsALinkInThePersonsOwnHome() throws {
        let own = URL(fileURLWithPath: tempUserSettingsPath).deletingLastPathComponent()
        let dotfiles = try makeTemporaryDirectory(prefix: "burin-hooks-dotfiles")
        let saved = dotfiles.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: own.deletingLastPathComponent(), withIntermediateDirectories: true)

        for (link, target) in [(own, dotfiles), (own.appendingPathComponent("settings.json"), saved)] {
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: saved)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            try HooksEngine().saveHook(
                projectRoot: "", scope: .user, event: .postToolUse, matcher: nil, filePattern: nil, command: "echo saved"
            )
            XCTAssertTrue(try String(contentsOf: saved, encoding: .utf8).contains("echo saved"), link.lastPathComponent)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
            try FileManager.default.removeItem(at: link)
        }
    }

    private func makeProjectRoot() throws -> String {
        let root = try makeTemporaryDirectory(prefix: "burin-hooks-project").path
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
        addTeardownBlock { WorkspaceTrustStore.shared.forget(projectRoot: root) }
        return root
    }

    private func writeSettings(_ contents: String, to path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func stdoutHookCommand(_ stdout: String) -> String {
        let shellEscaped = stdout.replacingOccurrences(of: "'", with: "'\"'\"'")
        return "printf '%s\\n' '\(shellEscaped)'"
    }

    private func jsonEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
