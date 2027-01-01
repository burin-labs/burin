import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class RunConfigurationManagerTests: XCTestCase {
    private var tempDir: String!
    private var runConfigDir: String!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinRunConfigTests-\(UUID().uuidString)")
        runConfigDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinRunConfigStore-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: runConfigDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: tempDir)
        try? FileManager.default.removeItem(atPath: runConfigDir)
        try await super.tearDown()
    }

    func testLoadForProjectAutoDetectsPackageAndMakefileConfigs() async throws {
        let packageJson = """
        {
          "scripts": {
            "start": "node app.js",
            "test": "npm test",
            "debug": "node --inspect app.js"
          }
        }
        """
        try packageJson.write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        try "build:\n\t@echo build\n".write(
            toFile: (tempDir as NSString).appendingPathComponent("Makefile"),
            atomically: true,
            encoding: .utf8
        )

        let manager = RunConfigurationManager(configDirectory: runConfigDir)
        await manager.loadForProject(tempDir).value

        XCTAssertTrue(manager.configurations.contains(where: { $0.name == "npm: start" && $0.type == .run }))
        XCTAssertTrue(manager.configurations.contains(where: { $0.name == "npm: test" && $0.type == .test }))
        XCTAssertTrue(manager.configurations.contains(where: { $0.name == "npm: debug" && $0.type == .debug }))
        XCTAssertTrue(manager.configurations.contains(where: { $0.name == "make: build" }))
    }

    func testLoadForProjectAutoDetectsNestedPackageAndPrefersActiveFileScope() async throws {
        let tuiDir = (tempDir as NSString).appendingPathComponent("tui")
        let srcDir = (tuiDir as NSString).appendingPathComponent("src")
        try FileManager.default.createDirectory(atPath: srcDir, withIntermediateDirectories: true)
        let rootPackageJson = """
        {
          "scripts": {
            "dev": "node root-dev.js"
          }
        }
        """
        try rootPackageJson.write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let packageJson = """
        {
          "scripts": {
            "build": "tsc",
            "dev": "tsx src/main.tsx",
            "test": "vitest run"
          }
        }
        """
        try packageJson.write(
            toFile: (tuiDir as NSString).appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let activeFile = (srcDir as NSString).appendingPathComponent("main.tsx")
        try "console.log('tui')\n".write(toFile: activeFile, atomically: true, encoding: .utf8)

        let manager = RunConfigurationManager(configDirectory: runConfigDir)
        await manager.loadForProject(tempDir).value

        let tuiDev = manager.configurations.first {
            $0.name == "tui: npm: dev" && $0.command == "npm run dev"
        }
        XCTAssertNotNil(tuiDev)
        XCTAssertEqual(tuiDev?.workingDirectory, tuiDir)
        XCTAssertEqual(manager.configurationToRun(in: tempDir, activeFilePath: activeFile)?.id, tuiDev?.id)

        let tuiTest = try XCTUnwrap(manager.configurations.first {
            $0.name == "tui: npm: test" && $0.command == "npm test"
        })
        manager.selectConfiguration(id: tuiTest.id)
        XCTAssertEqual(manager.configurationToRun(in: tempDir, activeFilePath: activeFile)?.id, tuiTest.id)
    }

    /// The project's profile lists its build among the checks, and the package
    /// file lists the same script.
    func testACommandFoundTwiceIsListedOnce() async throws {
        try #"{"scripts": {"dev": "vite", "build": "tsc"}}"#.write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"), atomically: true, encoding: .utf8
        )
        try RepoEnvironmentProfile(testCommands: [
            RepoEnvironmentCommand(id: "node-build", label: "Run Node build", command: "npm run build", reason: ""),
            RepoEnvironmentCommand(id: "lint", label: "Lint", command: "npx eslint .", reason: "")
        ]).save(projectRoot: tempDir)

        let manager = RunConfigurationManager(configDirectory: runConfigDir)
        await manager.loadForProject(tempDir).value

        XCTAssertEqual(manager.configurations.map(\.name).sorted(), ["npm: build", "npm: dev", "npx eslint ."])
        XCTAssertEqual(manager.configurations.first { $0.name == "npm: build" }?.type, .run)
    }

    func testSavedConfigurationsAreNeverMerged() async throws {
        try #"{"scripts": {"build": "tsc"}}"#.write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"), atomically: true, encoding: .utf8
        )
        let saving = RunConfigurationManager(configDirectory: runConfigDir, detectConfigurations: { _ in [] })
        await saving.loadForProject(tempDir).value
        saving.addConfiguration(RunConfiguration(name: "Build", command: "npm run build"))
        saving.addConfiguration(RunConfiguration(
            name: "Build for release", command: "npm run build", environmentVariables: ["NODE_ENV": "production"]
        ))

        let manager = RunConfigurationManager(configDirectory: runConfigDir)
        await manager.loadForProject(tempDir).value

        XCTAssertEqual(manager.configurations.map(\.name), ["Build", "Build for release"])
    }

    func testTheMenuMarksTheConfigurationThatRuns() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu needs macOS 14.4") }
        let manager = RunConfigurationManager(configDirectory: runConfigDir)
        manager.configurations = ["dev", "test", "build"].map { RunConfiguration(name: $0, command: "npm run \($0)") }

        let menu = NSHostingMenu(rootView: RunConfigMenuEntries(
            configManager: manager, currentId: manager.configurations[1].id
        ).toggleStyle(.burinCheckbox))
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()

        XCTAssertEqual(menu.items.map(\.title), ["dev", "test", "build"])
        XCTAssertEqual(menu.items.map { $0.state == .on }, [false, true, false])
        XCTAssertTrue(menu.items.allSatisfy { $0.image == nil }, "An entry's own picture can pass for the mark.")

        // A menu delivers its choice through the application, which a test
        // running alone has not made yet.
        _ = NSApplication.shared
        menu.performActionForItem(at: 2)
        XCTAssertEqual(manager.selectedConfigId, manager.configurations[2].id)
    }

    func testCustomConfigurationsPersistAcrossManagerInstances() async {
        let manager = RunConfigurationManager(configDirectory: runConfigDir)
        await manager.loadForProject(tempDir).value
        let custom = RunConfiguration(
            name: "Custom Run",
            command: "swift run",
            workingDirectory: tempDir,
            type: .run,
            isAutoDetected: false
        )
        manager.addConfiguration(custom)

        let reloaded = RunConfigurationManager(configDirectory: runConfigDir)
        await reloaded.loadForProject(tempDir).value

        XCTAssertTrue(reloaded.configurations.contains(where: { $0.name == "Custom Run" && !$0.isAutoDetected }))

        let configFile = (configDirectory() as NSString).appendingPathComponent(projectHash(tempDir) + ".json")
        try? FileManager.default.removeItem(atPath: configFile)
    }

    func testTheSavedChoiceRunsBeforeTheSearchEnds() async throws {
        let key = "burin_selectedRunConfig", saved = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let manager = RunConfigurationManager(configDirectory: runConfigDir, detectConfigurations: { _ in [] })
        await manager.loadForProject(tempDir).value
        for name in ["one", "two"] { manager.addConfiguration(RunConfiguration(name: name, command: "true")) }
        manager.selectConfiguration(id: manager.configurations[1].id)

        let isSearching = expectation(description: "the search began")
        let mayEnd = DispatchSemaphore(value: 0)
        let reopened = RunConfigurationManager(configDirectory: runConfigDir, detectConfigurations: { _ in
            isSearching.fulfill()
            mayEnd.wait()
            return [RunConfiguration(name: "found", command: "false", isAutoDetected: true)]
        })
        let opening = reopened.loadForProject(tempDir)
        XCTAssertEqual(reopened.selectedConfig?.name, "two", "at once")
        await fulfillment(of: [isSearching], timeout: 30)
        XCTAssertEqual(reopened.selectedConfig?.name, "two", "while it searches")
        mayEnd.signal()
        await opening.value
        XCTAssertEqual(reopened.configurations.map(\.name), ["one", "two", "found"])
        XCTAssertEqual(reopened.selectedConfig?.name, "two", "after the search")
    }

    func testTerminalTabManagerLaunchCreatesActiveCommandSession() {
        let manager = TerminalTabManager(workingDirectory: tempDir)
        let request = TerminalLaunchRequest(
            title: "tui: npm: dev",
            command: "npm run dev",
            workingDirectory: tempDir,
            environment: ["npm_config_cache": ".burin/cache/npm"]
        )

        manager.launch(request)

        let session = manager.sessions.last
        XCTAssertEqual(session?.name, "tui: npm: dev")
        XCTAssertEqual(session?.workingDirectory, tempDir)
        XCTAssertEqual(session?.initialCommand, "npm run dev")
        XCTAssertEqual(session?.environment["npm_config_cache"], ".burin/cache/npm")
        XCTAssertEqual(manager.activeSessionId, session?.id)
    }

    private func configDirectory() -> String {
        runConfigDir
    }

    private func projectHash(_ path: String) -> String {
        let hash = path.utf8.reduce(0) { ($0 &<< 5) &- $0 &+ UInt64($1) }
        return String(hash, radix: 16)
    }
}
