import AcceptanceSupport
import XCTest
@testable import BurinCore

/// What a stand-in provider receives while a folder gains and loses trust.
final class FileCaptionTrustIntegrationTests: XCTestCase {
    func testAModelHearsOfAFolderOnlyWhileItIsTrusted() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        // This test writes settings and trust. Nothing below may run on a person's own home.
        let ownHome = BurinPlatformPaths.testProcessSandboxDirectory(
            temporaryDirectory: NSTemporaryDirectory(), processIdentifier: ProcessInfo.processInfo.processIdentifier
        )
        guard BurinPlatformPaths.burinDirectory == ownHome else {
            return XCTFail("needs the home that each test process makes for itself")
        }
        let project = FileManager.default.temporaryDirectory
            .appendingPathComponent("caption-trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let repository = project.appendingPathComponent("repository", isDirectory: true)
        let part = repository.appendingPathComponent("part", isDirectory: true)
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        git.arguments = ["git", "init", "-q", repository.path]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        try "one.swift\n".write(
            to: repository.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8
        )
        let names = ["one.swift", "two.swift"]
        let many = (1...8).map { "many\($0).swift" }
        for url in (names + many).map(project.appendingPathComponent) + [part.appendingPathComponent("one.swift")] {
            try "let value = 1\n".write(to: url, atomically: true, encoding: .utf8)
        }

        let receipt = project.appendingPathComponent(".requests.json")
        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/privacy-model-server.py")
        server.arguments = ["python3", fixture.path, receipt.path, String(ProcessInfo.processInfo.processIdentifier)]
        server.standardOutput = output
        try server.run()
        defer {
            server.terminate()
            server.waitUntilExit()
        }
        var address = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
            address.append(byte)
        }
        let endpoint = try XCTUnwrap(String(data: address, encoding: .utf8))
        XCTAssertTrue(endpoint.hasPrefix("http://127.0.0.1:"))
        // Ollama needs no key. The host keeps a key from the environment away from the script.
        let previous = ProcessInfo.processInfo.environment["OLLAMA_HOST"]
        setenv("OLLAMA_HOST", endpoint, 1)
        addTeardownBlock {
            if let previous { setenv("OLLAMA_HOST", previous, 1) } else { unsetenv("OLLAMA_HOST") }
        }
        try """
        {"fileBlurbs": {"enabled": true, "model": "ollama:llama-3.3-70b-versatile", "dailySpendCapUSD": 1}}
        """.write(toFile: BurinPlatformPaths.burinFile("config.json"), atomically: true, encoding: .utf8)
        XCTAssertTrue(FileBlurbSettings.load().enabled)

        // The stand-in may be writing the file right now.
        func received() -> Int {
            (try? JSONDecoder().decode([String].self, from: Data(contentsOf: receipt)))?.count ?? 0
        }
        func requests(for name: String, in folder: URL? = nil) async throws -> Int {
            let before = received()
            let report = await FileBlurbGenerationService.run(
                projectRoot: (folder ?? project).path, visiblePaths: [name]
            )
            XCTAssertNotNil(report, "the run must finish")
            return received() - before
        }
        let untrusted = try await requests(for: names[0])
        XCTAssertEqual(untrusted, 0, "nobody has trusted the folder yet")
        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project.path))
        let trusted = try await requests(for: names[0])
        XCTAssertGreaterThan(trusted, 0, "control: the same file is sent once the folder is trusted")

        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: part.path))
        let below = try await requests(for: "one.swift", in: part)
        XCTAssertEqual(below, 0, "the repository above the folder ignores this file")

        let before = received()
        let root = project.path
        let pass = Task { await FileBlurbGenerationService.run(projectRoot: root, visiblePaths: many) }
        let deadline = Date().addingTimeInterval(60)
        while received() == before, Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: project.path))
        let atTheEnd = received()
        _ = await pass.value
        XCTAssertGreaterThan(atTheEnd, before, "control: the pass was sending")
        XCTAssertLessThanOrEqual(received() - atTheEnd, 1, "only a request already on its way may still arrive")
        XCTAssertLessThan(received() - before, many.count, "the pass ended early")
        let takenAway = try await requests(for: names[1])
        XCTAssertEqual(takenAway, 0, "trust was taken away")
        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project.path))
        let givenBack = try await requests(for: names[1])
        XCTAssertGreaterThan(givenBack, 0, "control: only the missing trust held the file back")
    }
}
