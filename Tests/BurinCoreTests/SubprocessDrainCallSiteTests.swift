import Foundation
import XCTest
@testable import BurinCore

final class SubprocessDrainCallSiteTests: XCTestCase {
    func testPRMonitorDrainsBothStreamsAndPreservesCallerValues() async throws {
        let fixture = try SubprocessCaptureFixture(body: """
        assert sys.argv[1:] == ["value with spaces"]
        assert os.path.exists("cwd-control")
        sys.stdout.write("path=" + os.environ.get("PATH", "") + "\\n")
        sys.stdout.write("x" * 262144 + "OUT_END  \\n")
        sys.stdout.flush()
        sys.stderr.write("y" * 262144 + "ERR_END  \\n")
        sys.stderr.flush()
        sys.exit(23)
        """)
        defer { fixture.remove() }
        try Data().write(to: fixture.directory.appendingPathComponent("cwd-control"))

        let result = await PRMonitorHostShell.run(
            executable: fixture.executable.path,
            arguments: ["value with spaces"],
            currentDirectory: fixture.directory.path
        )

        XCTAssertEqual(result.exitCode, 23)
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let expected = "path=\(path)\n" + String(repeating: "x", count: 262_144)
            + "OUT_END  \n\n" + String(repeating: "y", count: 262_144) + "ERR_END  \n"
        XCTAssertTrue(result.output == expected,
            "Both complete streams and caller formatting must survive. "
                + "Actual prefix: \(String(result.output.prefix(1024)).debugDescription); "
                + "expected prefix: \(String(expected.prefix(1024)).debugDescription); "
                + "actual bytes: \(result.output.utf8.count), expected bytes: \(expected.utf8.count)")
    }

    func testCrystallizationDrainsBothStreamsAndPreservesCallerValues() async throws {
        let fixture = try SubprocessCaptureFixture(body: """
        assert sys.argv[1:] == ["crystallize", "shadow", "bundle with spaces"]
        sys.stdout.write("cwd=" + os.getcwd() + "\\npath=" + os.environ.get("PATH", "") + "\\n")
        sys.stdout.write("x" * 262144 + "OUT_END  \\n")
        sys.stdout.flush()
        sys.stderr.write("y" * 262144 + "ERR_END  \\n")
        sys.stderr.flush()
        sys.exit(23)
        """)
        defer { fixture.remove() }

        let result = try await HarnCLIShadowExecutor.invoke(
            binary: fixture.executable.path, bundleDirectory: "bundle with spaces"
        )

        XCTAssertEqual(result.exitCode, 23)
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let expected = "cwd=\(FileManager.default.currentDirectoryPath)\npath=\(path)\n"
            + String(repeating: "x", count: 262_144) + "OUT_END  \n"
        XCTAssertTrue(result.stdout == expected,
            "The complete stdout, inherited directory and environment must survive. "
                + "Actual prefix: \(String(result.stdout.prefix(1024)).debugDescription); "
                + "expected prefix: \(String(expected.prefix(1024)).debugDescription); "
                + "actual bytes: \(result.stdout.utf8.count), expected bytes: \(expected.utf8.count)")
        XCTAssertTrue(result.stderr == String(repeating: "y", count: 262_144) + "ERR_END  \n",
            "The complete stderr and trailing whitespace must survive")
    }
}
