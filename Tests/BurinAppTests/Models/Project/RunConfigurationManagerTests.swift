import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class RunConfigurationManagerTests: XCTestCase {
    private var tempDir: String!
    private var runConfigDir: String!
    private var savedChoices: [String: Any]?

    override func setUp() async throws {
        try await super.setUp()
        savedChoices = UserDefaults.standard.dictionary(forKey: "burin_runChoices")
        tempDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinRunConfigTests-\(UUID().uuidString)")
        runConfigDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("BurinRunConfigStore-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: runConfigDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: tempDir)
        try? FileManager.default.removeItem(atPath: runConfigDir)
        UserDefaults.standard.set(savedChoices, forKey: "burin_runChoices")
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

        let manager = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
        await manager.findConfigurations()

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

        let manager = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
        await manager.findConfigurations()

        let tuiDev = manager.configurations.first {
            $0.name == "tui: npm: dev" && $0.command == "npm run dev"
        }
        XCTAssertNotNil(tuiDev)
        XCTAssertEqual(tuiDev?.workingDirectory, tuiDir)
        XCTAssertEqual(manager.configurationToRun(activeFilePath: activeFile)?.id, tuiDev?.id)

        let tuiTest = try XCTUnwrap(manager.configurations.first {
            $0.name == "tui: npm: test" && $0.command == "npm test"
        })
        manager.selectConfiguration(id: tuiTest.id)
        XCTAssertEqual(manager.configurationToRun(activeFilePath: activeFile)?.id, tuiTest.id)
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

        let manager = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
        await manager.findConfigurations()

        XCTAssertEqual(manager.configurations.map(\.name).sorted(), ["npm: build", "npm: dev", "npx eslint ."])
        XCTAssertEqual(manager.configurations.first { $0.name == "npm: build" }?.type, .run)
    }

    func testSavedConfigurationsAreNeverMerged() async throws {
        try #"{"scripts": {"build": "tsc"}}"#.write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"), atomically: true, encoding: .utf8
        )
        let saving = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir, detectConfigurations: { _ in [] })
        await saving.findConfigurations()
        saving.addConfiguration(RunConfiguration(name: "Build", command: "npm run build"))
        saving.addConfiguration(RunConfiguration(
            name: "Build for release", command: "npm run build", environmentVariables: ["NODE_ENV": "production"]
        ))

        let manager = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
        await manager.findConfigurations()

        XCTAssertEqual(manager.configurations.map(\.name), ["Build", "Build for release"])
    }

    func testAChosenCommandIsStillChosenWhenTheProjectOpensAgain() async throws {
        try #"{"scripts": {"dev": "vite", "build": "tsc", "lint": "eslint ."}}"#.write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"), atomically: true, encoding: .utf8
        )
        let first = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
        await first.findConfigurations()
        let chosen = try XCTUnwrap(first.configurations.last)
        XCTAssertNotEqual(chosen.id, first.configurations.first?.id)
        first.selectConfiguration(id: chosen.id)

        let second = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
        await second.findConfigurations()
        XCTAssertEqual(second.selectedConfig?.name, chosen.name)

        // The person's own entries hide a found one that runs the same.
        second.addConfiguration(RunConfiguration(name: "Serve", command: "npx serve"))
        second.addConfiguration(RunConfiguration(name: "Mine", command: chosen.command))
        let third = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
        await third.findConfigurations()
        XCTAssertEqual(third.selectedConfig?.name, "Mine")
    }

    func testEachProjectKeepsItsOwnChoice() async throws {
        let folders = ["one", "two"].map { (tempDir as NSString).appendingPathComponent($0) }
        for folder in folders {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try #"{"scripts": {"dev": "vite", "build": "tsc", "lint": "eslint ."}}"#.write(
                toFile: (folder as NSString).appendingPathComponent("package.json"), atomically: true, encoding: .utf8
            )
        }
        var chosen: [String] = []
        for (folder, place) in zip(folders, [1, 2]) {
            let manager = RunConfigurationManager(projectRoot: folder, configDirectory: runConfigDir)
            await manager.findConfigurations()
            manager.selectConfiguration(id: manager.configurations[place].id)
            chosen.append(manager.configurations[place].name)
        }
        XCTAssertNotEqual(chosen[0], chosen[1])

        for (folder, name) in zip(folders, chosen) {
            let reopened = RunConfigurationManager(projectRoot: folder, configDirectory: runConfigDir)
            await reopened.findConfigurations()
            XCTAssertEqual(reopened.selectedConfig?.name, name)
        }
    }

    func testAnEditToAFoundEntryIsKept() async throws {
        try #"{"scripts": {"dev": "vite", "lint": "eslint ."}}"#.write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"), atomically: true, encoding: .utf8
        )
        func open() async -> RunConfigurationManager {
            let manager = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
            await manager.findConfigurations()
            return manager
        }
        let first = await open()
        var entry = try XCTUnwrap(first.configurations.last)
        let (name, command) = (entry.name, entry.command)
        first.selectConfiguration(id: entry.id)
        // The editor hands each entry back unchanged when it shows it.
        first.updateConfiguration(entry)
        XCTAssertTrue(try XCTUnwrap(first.configurations.last).isAutoDetected)
        entry.name = "Check"
        first.updateConfiguration(entry)

        // The same command under a new name still hides the found entry.
        let second = await open()
        XCTAssertEqual(second.selectedConfig?.name, "Check")
        XCTAssertEqual(second.configurations.filter { $0.command == command }.map(\.name), ["Check"])

        // A new command brings the found entry back beside it.
        entry = try XCTUnwrap(second.selectedConfig)
        entry.command += " --fix"
        second.updateConfiguration(entry)
        let third = await open()
        XCTAssertEqual(third.selectedConfig?.command, command + " --fix")
        XCTAssertEqual(third.configurations.filter { $0.command == command }.map(\.name), [name])
        XCTAssertEqual(Set(third.configurations.map(\.id)).count, third.configurations.count, "two entries share an id")
    }

    func testTheMenuMarksTheConfigurationThatRuns() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu needs macOS 14.4") }
        let manager = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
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
        let manager = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
        await manager.findConfigurations()
        let custom = RunConfiguration(
            name: "Custom Run",
            command: "swift run",
            workingDirectory: tempDir,
            type: .run,
            isAutoDetected: false
        )
        manager.addConfiguration(custom)

        let reloaded = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir)
        await reloaded.findConfigurations()

        XCTAssertTrue(reloaded.configurations.contains(where: { $0.name == "Custom Run" && !$0.isAutoDetected }))

        let configFile = (configDirectory() as NSString).appendingPathComponent(projectHash(tempDir) + ".json")
        try? FileManager.default.removeItem(atPath: configFile)
    }

    func testTheSavedChoiceRunsBeforeTheSearchEnds() async throws {
        let manager = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir, detectConfigurations: { _ in [] })
        await manager.findConfigurations()
        for name in ["one", "two"] { manager.addConfiguration(RunConfiguration(name: name, command: "true")) }
        manager.selectConfiguration(id: manager.configurations[1].id)

        let isSearching = expectation(description: "the search began")
        let mayEnd = DispatchSemaphore(value: 0)
        let reopened = RunConfigurationManager(projectRoot: tempDir, configDirectory: runConfigDir, detectConfigurations: { _ in
            isSearching.fulfill()
            mayEnd.wait()
            return [RunConfiguration(name: "found", command: "false", isAutoDetected: true)]
        })
        XCTAssertEqual(reopened.selectedConfig?.name, "two", "at once")
        let opening = Task { await reopened.findConfigurations() }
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

    func testARunConfigurationWaitsUntilItsFolderIsTrusted() {
        let manager = TerminalTabManager(workingDirectory: tempDir)
        let before = manager.sessions.count
        var request = TerminalLaunchRequest(title: "build", command: "make build", workingDirectory: tempDir)
        request.projectRoot = tempDir

        WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: tempDir)
        XCTAssertFalse(manager.launch(request))
        XCTAssertEqual(manager.sessions.count, before)

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: tempDir)
        XCTAssertTrue(manager.launch(request))
        XCTAssertEqual(manager.sessions.count, before + 1)
    }

    private func configDirectory() -> String {
        runConfigDir
    }

    private func projectHash(_ path: String) -> String {
        let hash = path.utf8.reduce(0) { ($0 &<< 5) &- $0 &+ UInt64($1) }
        return String(hash, radix: 16)
    }
}
