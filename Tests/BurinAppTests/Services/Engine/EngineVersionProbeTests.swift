import XCTest
@testable import BurinApp

final class EngineVersionProbeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
    }

    func testRunSurfacesStdoutAndExitCode() throws {
        let binary = makeExecutable(
            named: "harn",
            stdout: "harn 0.8.25\n",
            stderr: "",
            exitCode: 0
        )
        let result = try EngineVersionProbe.run(
            environment: ["BURIN_HARN_BINARY": binary],
            runProcess: fakeRunProcess(
                expectedPath: binary,
                stdout: "harn 0.8.25\n",
                stderr: "",
                exitCode: 0
            )
        )
        XCTAssertEqual(result.binaryPath, binary)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, "harn 0.8.25\n")
    }

    func testRunThrowsWhenNoBinaryAvailable() {
        XCTAssertThrowsError(
            try EngineVersionProbe.run(
                environment: [
                    "PATH": "/nonexistent-burin-probe-test"
                ],
                findBinary: { _ in nil }
            )
        ) { error in
            guard let probeError = error as? EngineVersionProbeError else {
                XCTFail("Expected EngineVersionProbeError, got \(error)")
                return
            }
            switch probeError {
            case .binaryNotFound:
                break
            default:
                XCTFail("Expected .binaryNotFound, got \(probeError)")
            }
        }
    }

    func testSummarizeIncludesKindAndBody() {
        let result = EngineVersionResult(
            binaryPath: "/usr/local/bin/harn",
            stdout: "harn 0.8.25\n",
            stderr: "",
            exitCode: 0
        )
        let summary = EngineVersionProbe.summarize(result)
        XCTAssertTrue(summary.contains("[harn]"), "summary missing kind: \(summary)")
        XCTAssertTrue(summary.contains("/usr/local/bin/harn"), "summary missing path: \(summary)")
        XCTAssertTrue(summary.contains("harn 0.8.25"), "summary missing version: \(summary)")
    }

    private func makeExecutable(
        named name: String,
        stdout: String = "",
        stderr: String = "",
        exitCode: Int32 = 0
    ) -> String {
        let url = tempDir.appendingPathComponent(name)
        FileManager.default.createFile(
            atPath: url.path,
            contents: Data("#!/bin/sh\n".utf8),
            attributes: [.posixPermissions: 0o755]
        )
        return url.path
    }

    private func fakeRunProcess(
        expectedPath: String,
        stdout: String,
        stderr: String,
        exitCode: Int32
    ) -> (URL, [String]) throws -> EngineProcessOutput {
        return { url, args in
            XCTAssertEqual(url.path, expectedPath)
            XCTAssertEqual(args, ["--version"])
            return EngineProcessOutput(
                stdout: Data(stdout.utf8),
                stderr: Data(stderr.utf8),
                exitCode: exitCode
            )
        }
    }
}
