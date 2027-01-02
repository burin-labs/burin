import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class HarnpackImportFlowTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("harnpack-flow-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    private func makeStore() -> HarnpackTrustStore {
        HarnpackTrustStore(filePath: tempDir.appendingPathComponent("trust.json").path)
    }

    private static func makePreview(bundleId: String = "hello", graphDigest: String = "sha256:abc") -> HarnWorkflowPreview {
        HarnWorkflowPreview(
            schemaVersion: 2,
            bundleId: bundleId,
            bundleVersion: "0.0.0",
            workflowId: "\(bundleId)_pack",
            workflowVersion: 1,
            graphDigest: graphDigest,
            validation: HarnWorkflowPreviewValidation(
                valid: true,
                bundleId: bundleId,
                workflowId: "\(bundleId)_pack",
                graphDigest: graphDigest,
                errors: [],
                warnings: []
            ),
            triggers: [],
            connectors: [],
            environment: HarnWorkflowPreviewEnvironment(
                repoSetupProfile: nil,
                worktreePolicy: "host_managed",
                commandGates: []
            ),
            nodes: [],
            edges: []
        )
    }

    private static func makeReceipt(
        bundleId: String = "hello",
        workflowId: String? = nil
    ) -> HarnWorkflowRunReceipt {
        HarnWorkflowRunReceipt(
            schemaVersion: 2,
            receiptType: "harn.workflow_bundle.run",
            bundleId: bundleId,
            bundleVersion: "0.0.0",
            workflowId: workflowId ?? "\(bundleId)_pack",
            workflowVersion: 1,
            graphDigest: "sha256:abc",
            runId: "bundle_run_\(bundleId)_abc",
            triggerId: "manual",
            eventIds: [],
            status: "completed",
            executedNodes: [
                HarnWorkflowExecutedNode(
                    nodeId: "entry",
                    kind: "action",
                    promptCapsule: nil,
                    status: "completed"
                )
            ]
        )
    }

    private static func makeResult(savedTo: String?) -> HarnWorkflowRunReceiptResult {
        HarnWorkflowRunReceiptResult(
            receipt: makeReceipt(),
            receiptJSON: Data("{}".utf8),
            savedTo: savedTo,
            exitCode: 0
        )
    }

    func testUnsignedHappyPathWithAllowAndRemember() throws {
        let trustStore = makeStore()
        var asked = 0
        let outcome = try HarnpackImportFlow.execute(
            bundlePath: "/tmp/foo.harnpack",
            projectRoot: tempDir.path,
            trustStore: trustStore,
            previewProvider: { _, _ in Self.makePreview() },
            runProvider: { _, _, receiptOutPath in
                XCTAssertTrue(receiptOutPath.contains(".burin/receipts"))
                return Self.makeResult(savedTo: receiptOutPath)
            },
            askForTrust: { _ in
                asked += 1
                return .allowAndRemember
            }
        )
        XCTAssertEqual(asked, 1)
        if case .ran(let release, let savedTo) = outcome {
            XCTAssertEqual(release.runId, "bundle_run_hello_abc")
            XCTAssertEqual(release.status, "completed")
            XCTAssertNotNil(savedTo)
        } else {
            XCTFail("Expected .ran outcome, got \(outcome)")
        }
        XCTAssertTrue(trustStore.isUnsignedAllowed(bundleId: "hello"))
        // F8: trusting one bundle must not silently approve another.
        XCTAssertFalse(trustStore.isUnsignedAllowed(bundleId: "other-bundle"))
    }

    func testThePackAndTheOpenFolderAreBothAskedAbout() throws {
        func run(
            preview: HarnpackImportFlow.PreviewProvider?, _ provider: HarnpackImportFlow.RunProvider?
        ) throws -> String {
            let outcome = try HarnpackImportFlow.execute(
                bundlePath: "missing.harnpack", projectRoot: tempDir.path, trustStore: makeStore(),
                previewProvider: preview, runProvider: provider, askForTrust: { _ in .allowOnce }
            )
            guard case .cancelled(let reason) = outcome else { return "ran" }
            return reason
        }
        let needsTrust = "Trust this folder to run its code."
        let preview: HarnpackImportFlow.PreviewProvider = { _, _ in Self.makePreview() }
        XCTAssertTrue(try run(preview: nil, nil).contains(needsTrust))
        XCTAssertTrue(try run(preview: preview, nil).contains(needsTrust), "allowing the pack does not trust the folder")

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: tempDir.path)
        XCTAssertFalse(try run(preview: nil, nil).contains(needsTrust))
        XCTAssertFalse(try run(preview: preview, nil).contains(needsTrust))
    }

    func testUnsignedDenyAbortsAndDoesNotPersistOverride() throws {
        let trustStore = makeStore()
        let outcome = try HarnpackImportFlow.execute(
            bundlePath: "/tmp/foo.harnpack",
            projectRoot: tempDir.path,
            trustStore: trustStore,
            previewProvider: { _, _ in Self.makePreview() },
            runProvider: { _, _, _ in
                XCTFail("Should not invoke run provider after deny")
                return Self.makeResult(savedTo: nil)
            },
            askForTrust: { _ in .deny }
        )
        if case .cancelled(let reason) = outcome {
            XCTAssertTrue(reason.contains("unsigned"), "Expected unsigned in reason, got: \(reason)")
        } else {
            XCTFail("Expected .cancelled outcome, got \(outcome)")
        }
        XCTAssertFalse(trustStore.isUnsignedAllowed(bundleId: "hello"))
    }

    func testPreviouslyTrustedUnsignedDoesNotPromptAgain() throws {
        let trustStore = makeStore()
        _ = trustStore.trustUnsigned(bundleId: "hello")
        var asked = 0
        let outcome = try HarnpackImportFlow.execute(
            bundlePath: "/tmp/foo.harnpack",
            projectRoot: tempDir.path,
            trustStore: trustStore,
            previewProvider: { _, _ in Self.makePreview() },
            runProvider: { _, _, receiptOutPath in Self.makeResult(savedTo: receiptOutPath) },
            askForTrust: { _ in
                asked += 1
                return .deny
            }
        )
        XCTAssertEqual(asked, 0)
        if case .ran = outcome {
            // ok
        } else {
            XCTFail("Expected .ran outcome, got \(outcome)")
        }
    }

    func testAllowOnceRunsButDoesNotPersistOverride() throws {
        let trustStore = makeStore()
        let outcome = try HarnpackImportFlow.execute(
            bundlePath: "/tmp/foo.harnpack",
            projectRoot: tempDir.path,
            trustStore: trustStore,
            previewProvider: { _, _ in Self.makePreview() },
            runProvider: { _, _, receiptOutPath in Self.makeResult(savedTo: receiptOutPath) },
            askForTrust: { _ in .allowOnce }
        )
        if case .ran = outcome {
            // ok
        } else {
            XCTFail("Expected .ran outcome, got \(outcome)")
        }
        XCTAssertFalse(trustStore.isUnsignedAllowed(bundleId: "hello"))
    }

    func testPreviewFailureSurfacesAsCancelled() throws {
        struct StubError: LocalizedError {
            var errorDescription: String? { "preview boom" }
        }
        let trustStore = makeStore()
        let outcome = try HarnpackImportFlow.execute(
            bundlePath: "/tmp/foo.harnpack",
            projectRoot: tempDir.path,
            trustStore: trustStore,
            previewProvider: { _, _ in throw StubError() },
            runProvider: { _, _, _ in
                XCTFail("Should not invoke run provider after preview failure")
                return Self.makeResult(savedTo: nil)
            },
            askForTrust: { _ in
                XCTFail("Should not prompt for trust after preview failure")
                return .deny
            }
        )
        if case .cancelled(let reason) = outcome {
            XCTAssertTrue(reason.contains("preview boom"))
        } else {
            XCTFail("Expected .cancelled outcome, got \(outcome)")
        }
    }

    func testReleaseAlertBodyRendersExpectedFields() throws {
        let release = Self.makeReceipt(bundleId: "receipt-bundle", workflowId: "workflow-fixture")
        let receiptPath = "/tmp/r.json"
        let body = HarnpackReleaseAlert.renderBody(release: release, savedTo: receiptPath)
        XCTAssertTrue(body.contains(String(localized: "The steps in this pack were not run.")))
        XCTAssertFalse(body.contains(release.status), "the receipt says completed, but no step ran")
        XCTAssertTrue(body.contains(release.bundleId))
        XCTAssertTrue(body.contains(release.workflowId))
        XCTAssertTrue(body.contains(release.graphDigest))
        XCTAssertTrue(body.contains(try XCTUnwrap(release.executedNodes.first).nodeId))
        XCTAssertTrue(body.contains(receiptPath))
    }
}
