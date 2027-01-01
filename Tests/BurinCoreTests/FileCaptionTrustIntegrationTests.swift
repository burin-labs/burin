import AcceptanceSupport
import XCTest
@testable import BurinCore

/// What a stand-in provider receives while a folder gains and loses trust.
final class FileCaptionTrustIntegrationTests: XCTestCase {
    func testAModelHearsOfAFolderOnlyWhileItIsTrusted() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let project = FileManager.default.temporaryDirectory
            .appendingPathComponent("caption-trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let names = ["one.swift", "two.swift"]
        for name in names {
            try "let value = 1\n".write(to: project.appendingPathComponent(name), atomically: true, encoding: .utf8)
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
        for (key, value) in ["GROQ_BASE_URL": endpoint + "/v1", "GROQ_API_KEY": "synthetic-caption-probe"] {
            let previous = ProcessInfo.processInfo.environment[key]
            setenv(key, value, 1)
            addTeardownBlock {
                if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
            }
        }
        // This test process has a Burin home of its own.
        try """
        {"privacy": {"inferenceReach": "anyHosted", "allowTrainingDiscounts": true},
         "fileBlurbs": {"enabled": true, "model": "groq:llama-3.3-70b-versatile", "dailySpendCapUSD": 1}}
        """.write(toFile: BurinPlatformPaths.burinFile("config.json"), atomically: true, encoding: .utf8)
        XCTAssertTrue(FileBlurbSettings.load().enabled)

        func requests(for name: String) async throws -> Int {
            let received = { try JSONDecoder().decode([String].self, from: Data(contentsOf: receipt)).count }
            let before = try received()
            let report = await FileBlurbGenerationService.run(projectRoot: project.path, visiblePaths: [name])
            XCTAssertNotNil(report, "the run must finish")
            return try received() - before
        }
        let untrusted = try await requests(for: names[0])
        XCTAssertEqual(untrusted, 0, "nobody has trusted the folder yet")
        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project.path))
        let trusted = try await requests(for: names[0])
        XCTAssertGreaterThan(trusted, 0, "control: the same file is sent once the folder is trusted")
        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: project.path))
        let takenAway = try await requests(for: names[1])
        XCTAssertEqual(takenAway, 0, "trust was taken away")
    }
}
