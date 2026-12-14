import Foundation
import XCTest
@testable import BurinApp

final class BoundedCLIProcessRunnerTests: XCTestCase {
    func testCompletedResultRedactsProviderSecretsFromProcessOutput() {
        let result = BoundedCLIProcessRunner.completedResult(
            capturedOutput:
            """
            FIREWORKS_API_KEY=fireworks-normal-secret
            Authorization: Bearer provider-bearer-secret
            x-api-key: provider-api-key-secret
            """,
            exitCode: 0
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.output.contains("FIREWORKS_API_KEY=[redacted]"))
        XCTAssertTrue(result.output.contains("Authorization: Bearer [redacted]"))
        XCTAssertTrue(result.output.contains("x-api-key: [redacted]"))
        XCTAssertFalse(result.output.contains("fireworks-normal-secret"))
        XCTAssertFalse(result.output.contains("provider-bearer-secret"))
        XCTAssertFalse(result.output.contains("provider-api-key-secret"))
    }

    func testTimeoutResultRedactsCapturedProviderSecrets() {
        let result = BoundedCLIProcessRunner.timeoutResult(
            capturedOutput: "Authorization: Basic provider-timeout-secret\n"
        )

        XCTAssertEqual(result.exitCode, -1)
        XCTAssertTrue(result.output.contains("Timed out while running CLI."))
        XCTAssertTrue(result.output.contains("Authorization: Basic [redacted]"))
        XCTAssertFalse(result.output.contains("provider-timeout-secret"))
    }

    func testRunExecutesShortLivedProcessSmoke() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeExecutableScript(
            """
            #!/bin/sh
            printf '%s\\n' 'harn-cli-process-smoke'
            """,
            in: directory
        )

        let result = await BoundedCLIProcessRunner.run(
            binaryPath: script.path,
            arguments: [],
            projectRoot: directory.path,
            environment: [:],
            timeoutSeconds: 10
        )

        XCTAssertEqual(result, BoundedCLIProcessResult(output: "harn-cli-process-smoke", exitCode: 0))
    }

    func testStreamingRunnerPublishesOnlyTypedStandardOutputLines() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeExecutableScript(
            """
            #!/bin/sh
            printf '%s\n' '{"schemaVersion":1,"ok":true,"data":{"sequence":1}}'
            printf '%s\n' 'provider diagnostic with secret-value' >&2
            printf '%s\n' '{"schemaVersion":1,"ok":true,"data":{"sequence":2}}'
            """,
            in: directory
        )
        let lines = LockedStringCollector()

        let invocation = BoundedCLIProcessInvocation(
            binaryPath: script.path,
            arguments: [],
            projectRoot: directory.path,
            environment: [:],
            timeoutSeconds: 10
        )
        let result = await BoundedCLIProcessRunner.runStreamingStandardOutput(invocation) { line in
            lines.append("\(line)\n")
        }

        XCTAssertEqual(result, BoundedCLIProcessResult(output: "", exitCode: 0))
        let streamed = lines.joined()
        XCTAssertTrue(streamed.contains("\"sequence\":1"))
        XCTAssertTrue(streamed.contains("\"sequence\":2"))
        XCTAssertFalse(streamed.contains("provider diagnostic"))
        XCTAssertFalse(streamed.contains("secret-value"))
    }

    func testStreamingRunnerBoundsUnterminatedOversizedLinesAndResumes() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeExecutableScript(
            """
            #!/bin/sh
            dd if=/dev/zero bs=2048 count=1 2>/dev/null | tr '\\000' x
            printf '\n%s\n' 'valid-next-line'
            """,
            in: directory
        )
        let lines = LockedStringCollector()

        let result = await BoundedCLIProcessRunner.runStreamingStandardOutput(
            BoundedCLIProcessInvocation(
                binaryPath: script.path,
                arguments: [],
                projectRoot: directory.path,
                environment: [:],
                timeoutSeconds: 10,
                maximumLineBytes: 1_024
            )
        ) { line in
            lines.append("\(line)\n")
        }

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(
            lines.joined(),
            "__BURIN_OVERSIZED_HARN_OUTPUT_LINE__\nvalid-next-line\n"
        )
    }

    func testStreamingRunnerMarksInvalidUTF8InsteadOfSilentlyDroppingProtocolInput() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeExecutableScript(
            """
            #!/bin/sh
            printf '\\377\\nvalid-next-line\\n'
            """,
            in: directory
        )
        let lines = LockedStringCollector()

        let result = await BoundedCLIProcessRunner.runStreamingStandardOutput(
            BoundedCLIProcessInvocation(
                binaryPath: script.path,
                arguments: [],
                projectRoot: directory.path,
                environment: [:],
                timeoutSeconds: 10
            )
        ) { line in
            lines.append("\(line)\n")
        }

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(
            lines.joined(),
            "__BURIN_INVALID_UTF8_HARN_OUTPUT_LINE__\nvalid-next-line\n"
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-cli-runner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeExecutableScript(_ contents: String, in directory: URL) throws -> URL {
        let script = directory.appendingPathComponent("fake-harn.sh")
        try contents.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }
}

private final class LockedStringCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func joined() -> String {
        lock.lock()
        defer { lock.unlock() }
        return values.joined()
    }
}
