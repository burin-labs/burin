import Foundation
import XCTest
import AcceptanceSupport
@testable import BurinCore

final class HarnWorkflowPatchRunnerTests: XCTestCase {
    func testValidateInvocationShapeAndDecode() throws {
        let scratch = try ScratchSpace()
        defer { scratch.cleanup() }

        let bundleURL = scratch.write(named: "pr-monitor.bundle.json", bytes: validBundleJSON)
        let patchURL = scratch.write(named: "patch.json", bytes: validPatchJSON)
        let fakeHarn = scratch.writeExecutable(named: "harn")
        let fixturePayload = try Self.loadFixtureString(named: "pr-monitor-verifier.validation")

        let captured = MutexBox<HarnWorkflowPreviewRunner.LaunchInvocation?>(initialState: nil)
        let runner = HarnWorkflowPatchRunner { invocation in
            captured.withLock { $0 = invocation }
            return HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 0,
                stdout: Self.envelope(fixturePayload),
                stderr: ""
            )
        }

        let report = try runner.validate(
            bundlePath: bundleURL.lastPathComponent,
            patchPath: patchURL.lastPathComponent,
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false)
        )

        XCTAssertTrue(report.valid)
        XCTAssertEqual(report.bundleId, "pr-monitor")

        let invocation = try XCTUnwrap(captured.withLock { $0 })
        XCTAssertEqual(invocation.executable, fakeHarn.path)
        XCTAssertEqual(invocation.arguments, [
            "workflow", "patch", "validate",
            "--bundle", bundleURL.standardizedFileURL.path,
            "--patch", patchURL.standardizedFileURL.path,
            "--json"
        ])
        XCTAssertEqual(invocation.currentDirectory, scratch.root.path)
    }

    func testValidatePassesParentCeilingFlag() throws {
        let scratch = try ScratchSpace()
        defer { scratch.cleanup() }

        let bundleURL = scratch.write(named: "bundle.json", bytes: validBundleJSON)
        let patchURL = scratch.write(named: "patch.json", bytes: validPatchJSON)
        let parentURL = scratch.write(named: "parent.json", bytes: parentCeilingJSON)
        let fakeHarn = scratch.writeExecutable(named: "harn")
        let fixturePayload = try Self.loadFixtureString(named: "pr-monitor-verifier.ceiling-violation")

        let captured = MutexBox<HarnWorkflowPreviewRunner.LaunchInvocation?>(initialState: nil)
        let runner = HarnWorkflowPatchRunner { invocation in
            captured.withLock { $0 = invocation }
            // Real harn exits 1 when valid: false; the runner must
            // still decode the JSON.
            return HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 1,
                stdout: Self.envelope(fixturePayload),
                stderr: ""
            )
        }

        let report = try runner.validate(
            bundlePath: bundleURL.lastPathComponent,
            patchPath: patchURL.lastPathComponent,
            parentCeilingPath: parentURL.lastPathComponent,
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false)
        )

        XCTAssertFalse(report.valid)
        XCTAssertTrue(report.widensParentCeiling)

        let invocation = try XCTUnwrap(captured.withLock { $0 })
        XCTAssertEqual(invocation.arguments, [
            "workflow", "patch", "validate",
            "--bundle", bundleURL.standardizedFileURL.path,
            "--patch", patchURL.standardizedFileURL.path,
            "--parent-ceiling", parentURL.standardizedFileURL.path,
            "--json"
        ])
    }

    func testApplyInjectsOutBundleArgument() throws {
        let scratch = try ScratchSpace()
        defer { scratch.cleanup() }

        let bundleURL = scratch.write(named: "bundle.json", bytes: validBundleJSON)
        let patchURL = scratch.write(named: "patch.json", bytes: validPatchJSON)
        let fakeHarn = scratch.writeExecutable(named: "harn")
        let fixturePayload = try Self.loadFixtureString(named: "pr-monitor-verifier.validation")
        let outputURL = scratch.root.appendingPathComponent("applied.bundle.json")

        let runner = HarnWorkflowPatchRunner { _ in
            // Simulate harn writing the new bundle. The launcher mock
            // is responsible for the side effect since we're not
            // spawning the real binary.
            try Data("{}".utf8).write(to: outputURL)
            return HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 0,
                stdout: Self.envelope(fixturePayload),
                stderr: ""
            )
        }

        let result = try runner.apply(
            bundlePath: bundleURL.lastPathComponent,
            patchPath: patchURL.lastPathComponent,
            outputBundlePath: outputURL.lastPathComponent,
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false)
        )

        XCTAssertEqual(result.outputBundlePath, outputURL.standardizedFileURL.path)
        XCTAssertTrue(result.report.valid)
    }

    func testApplyDetectsMissingOutputFile() throws {
        let scratch = try ScratchSpace()
        defer { scratch.cleanup() }

        let bundleURL = scratch.write(named: "bundle.json", bytes: validBundleJSON)
        let patchURL = scratch.write(named: "patch.json", bytes: validPatchJSON)
        let fakeHarn = scratch.writeExecutable(named: "harn")
        let fixturePayload = try Self.loadFixtureString(named: "pr-monitor-verifier.validation")

        let runner = HarnWorkflowPatchRunner { _ in
            // Harn promised an output file but didn't write one.
            HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 0,
                stdout: Self.envelope(fixturePayload),
                stderr: ""
            )
        }

        XCTAssertThrowsError(try runner.apply(
            bundlePath: bundleURL.lastPathComponent,
            patchPath: patchURL.lastPathComponent,
            outputBundlePath: "applied.bundle.json",
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false)
        )) { error in
            guard case HarnWorkflowPatchRunnerError.applyOutputMissing = error else {
                XCTFail("Expected applyOutputMissing, got \(error)")
                return
            }
        }
    }

    func testCommandFailedRaisedWhenStdoutEmpty() throws {
        let scratch = try ScratchSpace()
        defer { scratch.cleanup() }

        let bundleURL = scratch.write(named: "bundle.json", bytes: validBundleJSON)
        let patchURL = scratch.write(named: "patch.json", bytes: validPatchJSON)
        let fakeHarn = scratch.writeExecutable(named: "harn")

        let runner = HarnWorkflowPatchRunner { _ in
            HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 2,
                stdout: "",
                stderr: "bundle missing trigger\n"
            )
        }

        XCTAssertThrowsError(try runner.validate(
            bundlePath: bundleURL.lastPathComponent,
            patchPath: patchURL.lastPathComponent,
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false)
        )) { error in
            guard case let HarnWorkflowPatchRunnerError.commandFailed(exitCode, stderr) = error else {
                XCTFail("Expected commandFailed, got \(error)")
                return
            }
            XCTAssertEqual(exitCode, 2)
            XCTAssertEqual(stderr, "bundle missing trigger")
        }
    }

    func testInvalidJSONSurfacesAsInvalidReport() throws {
        let scratch = try ScratchSpace()
        defer { scratch.cleanup() }

        let bundleURL = scratch.write(named: "bundle.json", bytes: validBundleJSON)
        let patchURL = scratch.write(named: "patch.json", bytes: validPatchJSON)
        let fakeHarn = scratch.writeExecutable(named: "harn")

        let runner = HarnWorkflowPatchRunner { _ in
            HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 0,
                stdout: "{ not valid json",
                stderr: ""
            )
        }

        XCTAssertThrowsError(try runner.validate(
            bundlePath: bundleURL.lastPathComponent,
            patchPath: patchURL.lastPathComponent,
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false)
        )) { error in
            guard case HarnWorkflowPatchRunnerError.invalidReportJSON = error else {
                XCTFail("Expected invalidReportJSON, got \(error)")
                return
            }
        }
    }

    // MARK: - Helpers

    private static func loadFixtureString(named: String) throws -> String {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/WorkflowPatchProposals", isDirectory: true)
        return try WorkflowPatchProposalFixture.load(named: named, from: directory)
    }

    private static func envelope(_ data: String) -> String {
        """
        {"schemaVersion":1,"ok":true,"data":\(data),"error":null,"warnings":[]}
        """
    }

    private let validBundleJSON = "{\"id\":\"x\"}"
    private let validPatchJSON = "{\"schema_version\":1,\"id\":\"x\",\"operations\":[]}"
    private let parentCeilingJSON = """
    {
      "tools": [],
      "capabilities": {},
      "workspace_roots": [],
      "side_effect_level": "read_only"
    }
    """
}

/// Tiny helper for staging files in unit tests. Centralized here so
/// patch/proposal tests don't rebuild the same boilerplate per test.
struct ScratchSpace {
    let root: URL

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-patch-runner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func write(named: String, bytes: String) -> URL {
        let url = root.appendingPathComponent(named)
        try? Data(bytes.utf8).write(to: url)
        return url
    }

    @discardableResult
    func writeExecutable(named: String) -> URL {
        let url = root.appendingPathComponent(named)
        try? Data().write(to: url)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: url.path
        )
        return url
    }
}
