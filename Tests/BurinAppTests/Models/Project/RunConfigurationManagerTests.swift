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
        await manager.loadForProject(tempDir)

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
        await manager.loadForProject(tempDir)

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

    func testCustomConfigurationsPersistAcrossManagerInstances() async {
        let manager = RunConfigurationManager(configDirectory: runConfigDir)
        await manager.loadForProject(tempDir)
        let custom = RunConfiguration(
            name: "Custom Run",
            command: "swift run",
            workingDirectory: tempDir,
            type: .run,
            isAutoDetected: false
        )
        manager.addConfiguration(custom)

        let reloaded = RunConfigurationManager(configDirectory: runConfigDir)
        await reloaded.loadForProject(tempDir)

        XCTAssertTrue(reloaded.configurations.contains(where: { $0.name == "Custom Run" && !$0.isAutoDetected }))

        let configFile = (configDirectory() as NSString).appendingPathComponent(projectHash(tempDir) + ".json")
        try? FileManager.default.removeItem(atPath: configFile)
    }

    func testTheSavedChoiceRunsBeforeTheSearchEnds() async throws {
        let key = "burin_selectedRunConfig", saved = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let manager = RunConfigurationManager(configDirectory: runConfigDir, detectConfigurations: { _ in [] })
        await manager.loadForProject(tempDir)
        for name in ["one", "two"] { manager.addConfiguration(RunConfiguration(name: name, command: "true")) }
        manager.selectConfiguration(id: manager.configurations[1].id)

        let isSearching = expectation(description: "the search began")
        let mayEnd = DispatchSemaphore(value: 0)
        let reopened = RunConfigurationManager(configDirectory: runConfigDir, detectConfigurations: { _ in
            isSearching.fulfill()
            mayEnd.wait()
            return [RunConfiguration(name: "found", command: "false", isAutoDetected: true)]
        })
        let opening = Task { await reopened.loadForProject(tempDir) }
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
