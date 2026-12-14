import Foundation
import XCTest
@testable import BurinCore

final class HarnPythonEnvironmentStartupTests: XCTestCase {
    private final class CancellationDelegate: AgentDelegate {
        private let state = MutexBox(initialState: (cancelled: false, errors: [String]()))
        var cancelled: Bool { state.withLock { $0.cancelled } }
        var errors: [String] { state.withLock { $0.errors } }
        func agentDidCancel() { state.withLock { $0.cancelled = true } }
        func agentDidFail(error: String) { state.withLock { $0.errors.append(error) } }
    }

    func testAnAcceptedStopAtStartupCannotStartTheRuntime() async throws {
        let root = try fixture(report: ["schema": "burin.python_environment_startup.v1", "state": "not_present"])
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = MockAgentEnvironment(projectRoot: root.path)
        let delegate = CancellationDelegate()
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(selectedModelId: "offline", selectedProvider: "mock", harnBinaryPath: "/bin/false"),
            environment: environment,
            delegate: delegate
        )
        runner.cancel()
        await runner.run(task: "Do not start after a stop")
        XCTAssertTrue(delegate.cancelled)
        XCTAssertEqual(delegate.errors, [])
    }

    private func fixture(report: [String: Any], exitCode: Int = 0) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("python-startup-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".venv"), withIntermediateDirectories: true)
        try Data("home = /usr/bin\n".utf8).write(to: root.appendingPathComponent(".venv/pyvenv.cfg"))
        let executable = root.appendingPathComponent("burin-probe")
        let source = """
        #!/usr/bin/env python3
        import json,sys
        from pathlib import Path
        root = Path(__file__).parent
        assert sys.argv[1:3] == ['headless','--project']
        assert Path(sys.argv[3]).resolve() == root.resolve()
        assert sys.argv[4:] == ['--print-json','sandbox','probe','--python-environment','--mode','auto']
        sys.stdout.write((root / 'report.json').read_text())
        sys.exit(\(exitCode))
        """
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try JSONSerialization.data(withJSONObject: report).write(to: root.appendingPathComponent("report.json"))
        return root
    }

    private func read(_ root: URL) async -> String? {
        await HarnPythonEnvironmentStartup.notice(
            launcher: HarnRuntimeLauncher(kind: .burin, binaryPath: root.appendingPathComponent("burin-probe").path),
            projectRoot: root.path,
            mode: "auto",
            environment: [:]
        )
    }

    func testNativeStartupUsesTheOwnersNoticeAndReadOnlyArguments() async throws {
        let notice = "Burin cannot read the linked Python environment's pyvenv.cfg file."
        let root = try fixture(report: ["schema": "burin.python_environment_startup.v1", "state": "observed", "notice": notice])
        defer { try? FileManager.default.removeItem(at: root) }
        let observed = await read(root)
        XCTAssertEqual(observed, notice)
    }

    func testAnObservedReadableEnvironmentDoesNotShowADenial() async throws {
        let root = try fixture(report: ["schema": "burin.python_environment_startup.v1", "state": "observed", "notice": NSNull()])
        defer { try? FileManager.default.removeItem(at: root) }
        let observed = await read(root)
        XCTAssertNil(observed)
    }

    func testMissingMeasurementDoesNotSilentlyReadAsHealthy() async throws {
        let root = try fixture(report: ["schema": "burin.python_environment_startup.v1", "state": "unmeasured", "notice": NSNull()])
        defer { try? FileManager.default.removeItem(at: root) }
        let observed = await read(root)
        XCTAssertTrue(try XCTUnwrap(observed).contains("could not check access"))
    }

    func testAFailedProbeDoesNotProjectItsOutputAsAMeasuredNotice() async throws {
        let root = try fixture(report: ["schema": "burin.python_environment_startup.v1", "state": "observed", "notice": "untrusted result"], exitCode: 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let observed = await read(root)
        XCTAssertTrue(try XCTUnwrap(observed).contains("could not check access"))
    }
}
