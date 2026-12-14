import Foundation
import XCTest
@testable import BurinApp
import BurinCore

final class HarnProbeServiceTests: XCTestCase {
    func testRunTypecheckInvokesHarnProbeScriptWithWorkspaceTempDir() async throws {
        let root = try makeWorkspace()
        let capture = ProbeCommandCapture(output: """
        debug line
        {"schema":"harn.probe.v1","kind":"typecheck","outcome":"pass","observed":"typecheck outcome=pass errors=0 warnings=1","fact_id":"fact_123","evidence":{"trace_id":"probe_123","exit_code":0}}
        """)
        var resolvedConfig: HarnVMConfig?
        let service = HarnProbeService(
            binaryResolver: { config in
                resolvedConfig = config
                return "/usr/bin/harn"
            },
            commandRunner: { binaryPath, arguments, projectRoot, environment, timeoutSeconds in
                await capture.run(
                    binaryPath: binaryPath,
                    arguments: arguments,
                    projectRoot: projectRoot,
                    environment: environment,
                    timeoutSeconds: timeoutSeconds
                )
            }
        )

        let result = try await service.runTypecheck(
            fragment: "let value = \"ok\"",
            projectRoot: root.path
        )
        let invocation = await capture.invocation

        XCTAssertEqual(result.factID, "fact_123")
        XCTAssertEqual(result.evidence?.traceID, "probe_123")
        XCTAssertEqual(invocation?.binaryPath, "/usr/bin/harn")
        XCTAssertEqual(Array(invocation?.arguments.prefix(1) ?? []), ["run"])
        XCTAssertEqual(invocation?.projectRoot, root.path)
        XCTAssertEqual(
            invocation?.environment["TMPDIR"],
            root.appendingPathComponent(".burin/tmp").path
        )
        XCTAssertEqual(resolvedConfig?.extraEnvironment["HARN_PROJECT_ROOT"], root.path)
        let script = try XCTUnwrap(invocation?.script)
        XCTAssertTrue(script.contains(#"import { probe_typecheck } from "std/agent/probe""#))
        XCTAssertTrue(script.contains(#"probe_typecheck("let value = \"ok\"""#))
        XCTAssertTrue(script.contains(#"harn_binary: "/usr/bin/harn""#))
    }

    func testRunTypecheckRejectsEmptySelection() async throws {
        let service = HarnProbeService(
            binaryResolver: { _ in "/usr/bin/harn" },
            commandRunner: { _, _, _, _, _ in
                XCTFail("Command runner should not be called for an empty fragment")
                return BoundedCLIProcessResult(output: "", exitCode: 1)
            }
        )

        do {
            _ = try await service.runTypecheck(fragment: " \n ", projectRoot: "/tmp/project")
            XCTFail("Expected emptyFragment error")
        } catch let error as HarnProbeServiceError {
            XCTAssertEqual(error, .emptyFragment)
        }
    }

    private func makeWorkspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-probe-service-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
}

private actor ProbeCommandCapture {
    struct Invocation {
        let binaryPath: String
        let arguments: [String]
        let projectRoot: String
        let environment: [String: String]
        let timeoutSeconds: TimeInterval
        let script: String?
    }

    private let output: String
    private(set) var invocation: Invocation?

    init(output: String) {
        self.output = output
    }

    func run(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) -> BoundedCLIProcessResult {
        let script = arguments.dropFirst().first.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
        invocation = Invocation(
            binaryPath: binaryPath,
            arguments: arguments,
            projectRoot: projectRoot,
            environment: environment,
            timeoutSeconds: timeoutSeconds,
            script: script
        )
        return BoundedCLIProcessResult(output: output, exitCode: 0)
    }
}
