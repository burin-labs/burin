import AcceptanceSupport
import Foundation
import XCTest
@testable import BurinCore

/// Guards the one assumption the pipeline-tree readiness leg cannot check about
/// itself: that `HARN-MOD-001` is still what Harn emits for an unresolved
/// import.
///
/// The leg blocks a turn only on that code and deliberately fails open on any
/// output it does not recognize, because a readiness gate that blocks on its
/// own confusion breaks the product it protects. That choice has a cost: if
/// Harn renames the code, nothing turns red. The leg simply stops detecting
/// torn pipeline trees — the exact failure it exists to catch — and does so
/// silently.
///
/// So the rename has to break a test instead of the gate. This drives the real
/// binary against a deliberately unresolvable import and asserts the classifier
/// still reads the result as torn.
final class AgentRuntimeReadinessDiagnosticCanaryTests: XCTestCase {
    func testTheRealBinaryAcceptsTheModeDirectoryAsOneIntactProjection() throws {
        _ = try SubprocessIntegrationTestSupport.requireHarnBinary()

        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let resources = repository
            .appendingPathComponent("Sources/BurinCore/Resources", isDirectory: true)
        let modeDirectory = resources
            .appendingPathComponent("pipelines/mode", isDirectory: true)
        let capabilities = resources
            .appendingPathComponent("harn-static-check-capabilities.json")

        XCTAssertEqual(
            AgentRuntimeReadiness.runPipelineTreeCheck(modeDirectory.path, capabilities.path),
            .intact,
            "one directory check must cover the complete mode projection accepted by Harn"
        )
    }

    func testTheRealBinaryStillReportsAnUnresolvedImportTheWayTheCheckReadsIt() throws {
        let harn = try SubprocessIntegrationTestSupport.requireHarnBinary()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("readiness-canary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // The smallest tree that is torn in exactly the way a half-staged
        // pipeline projection is: an import with nothing behind it.
        let entry = root.appendingPathComponent("entry.harn")
        try """
            import { thing } from "./missing"

            fn main(_harness: Harness) {
                thing()
            }
            """.write(to: entry, atomically: true, encoding: .utf8)

        let result = try SubprocessDrain.run(
            executable: harn,
            arguments: ["check", entry.path],
            currentDirectory: root.path,
            environment: ProcessInfo.processInfo.environment,
            timeout: 60,
            drainQueueLabel: "burin.readiness.canary"
        )

        XCTAssertNotEqual(
            result.exitCode,
            0,
            "a tree whose import resolves to nothing must not check clean"
        )

        let verdict = AgentRuntimeReadiness.classifyPipelineCheck(
            exitCode: result.exitCode,
            output: result.combinedOutput
        )

        guard case .torn = verdict else {
            return XCTFail(
                """
                The readiness check no longer recognizes an unresolved import, so it has \
                stopped detecting torn pipeline trees without failing. Harn's diagnostic \
                code has most likely changed; update the code AgentRuntimeReadiness \
                matches on. Verdict was \(verdict). Harn said:
                \(result.combinedOutput)
                """
            )
        }
    }
}
