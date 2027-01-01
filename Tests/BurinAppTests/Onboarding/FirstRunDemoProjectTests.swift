import Foundation
import XCTest
@testable import BurinApp

final class FirstRunDemoProjectTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-first-run-demo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
    }

    func testBundledDemoProjectCopiesToWritableGitRepo() throws {
        let destination = tempDir.appendingPathComponent("demo-project", isDirectory: true)

        let projectURL = try FirstRunDemoProject.prepare(
            destinationURL: destination,
            initializeGit: true
        )

        XCTAssertEqual(projectURL, destination)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent(".git").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent(".burin/demo-fixture.jsonl").path))

        let readme = try String(
            contentsOf: destination.appendingPathComponent("README.md"),
            encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(readme.hasSuffix("Try asking the agent to fix the bug in `parser.js`."))
    }

    func testDemoWorksWithoutDeveloperTools() throws {
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: "/usr/bin/git"))
        XCTAssertNil(WorkspaceGit.executable(
            searchDirectories: ["/usr/bin"], developerToolsAvailable: { false }
        ))

        let destination = tempDir.appendingPathComponent("demo-project", isDirectory: true)
        _ = try FirstRunDemoProject.prepare(destinationURL: destination, gitExecutable: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent(".git").path))

        let before = try runSampleTest(at: destination)
        XCTAssertNotEqual(before.status, 0)
        XCTAssertTrue(before.output.contains("Expected [1,2,3], got [1,2]"), before.output)

        let parser = destination.appendingPathComponent("parser.js")
        let source = try String(contentsOf: parser, encoding: .utf8)
        XCTAssertTrue(source.contains("  return numbers\n"))
        try source.replacingOccurrences(of: "  return numbers\n", with: "  flush()\n  return numbers\n")
            .write(to: parser, atomically: true, encoding: .utf8)

        let after = try runSampleTest(at: destination)
        XCTAssertEqual(after.status, 0, after.output)
        XCTAssertTrue(after.output.contains("Parser tests passed"), after.output)
    }

    private func runSampleTest(at directory: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [directory.appendingPathComponent("scripts/test.sh").path]
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let text = try XCTUnwrap(String(bytes: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8))
        return (process.terminationStatus, text)
    }

    func testLaunchRequestPointsAtBundledMockFixture() throws {
        let projectURL = tempDir.appendingPathComponent("demo-project", isDirectory: true)
        try FileManager.default.createDirectory(
            at: projectURL.appendingPathComponent(".burin", isDirectory: true),
            withIntermediateDirectories: true
        )

        let request = FirstRunDemoProject.launchRequest(
            projectURL: projectURL,
            useOfflineMock: true
        )

        XCTAssertEqual(request.projectPath, projectURL.path)
        XCTAssertTrue(request.usesOfflineMock)
        XCTAssertEqual(
            request.mockFixturePath,
            projectURL.appendingPathComponent(".burin/demo-fixture.jsonl").path
        )
        XCTAssertEqual(request.prompt, FirstRunDemoProject.suggestedPrompt)
    }

    /// The offline sample answers from its own file, and never reaches a model.
    @MainActor
    func testOfflineDemoRunsOnItsPreparedAnswersUntilLiveIsChosen() throws {
        let projectURL = tempDir.appendingPathComponent("demo-project", isDirectory: true)
        let hidden = projectURL.appendingPathComponent(".burin", isDirectory: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try "{}\n".write(to: hidden.appendingPathComponent("demo-fixture.jsonl"), atomically: true, encoding: .utf8)
        let store = TestbenchRunSettingsStore.shared
        defer { store.configure(projectRoot: nil) }

        let offline = FirstRunDemoProject.launchRequest(projectURL: projectURL, useOfflineMock: true)
        FirstRunDemoProject.configureRunMode(for: offline)
        let plan = store.executionPlan(projectRoot: projectURL.path)
        XCTAssertFalse(plan.modelSource.requiresLiveProvider)
        XCTAssertEqual(plan.runtimeEnvironment["BURIN_LLM_MOCK_PATH"], offline.mockFixturePath)
        XCTAssertNil(plan.runtimeError)

        store.setMode(.live)
        let live = store.executionPlan(projectRoot: projectURL.path)
        XCTAssertTrue(live.modelSource.requiresLiveProvider)
        XCTAssertTrue(live.runtimeEnvironment.isEmpty)
    }
}
