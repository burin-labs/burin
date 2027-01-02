import XCTest
@testable import BurinApp

@MainActor
final class CrossRepoHandoffTests: XCTestCase {
    private var tempDir: URL!
    private var targetDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cross-repo-handoff-\(UUID().uuidString)", isDirectory: true)
        targetDir = tempDir.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        HandoffLaunchStore.shared.resetForTesting()
    }

    override func tearDown() async throws {
        HandoffLaunchStore.shared.resetForTesting()
        _ = SystemIntegrationActionHandler.shared.takeWaiting()
        try? FileManager.default.removeItem(at: tempDir)
        targetDir = nil
        tempDir = nil
        try await super.tearDown()
    }

    func testDeepLinkRoundTripsEnvelope() throws {
        let envelope = makeEnvelope()

        let url = try envelope.deepLinkURL()
        let decoded = try XCTUnwrap(HandoffEnvelope.decode(fromDeepLink: url))

        XCTAssertEqual(decoded, envelope)
    }

    func testDeepLinkRejectsMissingOrWrongEnvelope() throws {
        let missingURL = try XCTUnwrap(URL(string: "burin://handoff/"))
        XCTAssertThrowsError(try HandoffEnvelope.decode(fromDeepLink: missingURL)) { error in
            XCTAssertEqual(error as? HandoffEnvelopeURLCodecError, .missingEnvelope)
        }

        let wrongKind = makeEnvelope(kind: "other_handoff")
        let wrongKindURL = try wrongKind.deepLinkURL()
        XCTAssertThrowsError(try HandoffEnvelope.decode(fromDeepLink: wrongKindURL)) { error in
            XCTAssertEqual(error as? HandoffEnvelopeURLCodecError, .invalidKind("other_handoff"))
        }
    }

    func testLaunchStoreQueuesAndConsumesHandoffByTargetPath() {
        let envelope = makeEnvelope()

        XCTAssertTrue(HandoffLaunchStore.shared.launch(envelope))
        XCTAssertEqual(SystemIntegrationActionHandler.shared.takeWaiting(), [.openProject(path: targetDir.path)])
        XCTAssertEqual(HandoffLaunchStore.shared.pendingEnvelopeCount(forPrimaryPath: targetDir.path), 1)

        let consumed = HandoffLaunchStore.shared.consume(forPrimaryPath: targetDir.path)
        XCTAssertEqual(consumed, envelope)
        XCTAssertNil(HandoffLaunchStore.shared.consume(forPrimaryPath: targetDir.path))
    }

    func testLaunchStoreRejectsMissingTargetDirectory() {
        let envelope = makeEnvelope(targetPath: tempDir.appendingPathComponent("missing").path)

        XCTAssertFalse(HandoffLaunchStore.shared.launch(envelope))
        XCTAssertEqual(HandoffLaunchStore.shared.pendingEnvelopeCount(forPrimaryPath: envelope.targetPrimaryPath), 0)
    }

    private func makeEnvelope(
        kind: String = HandoffEnvelope.defaultKind,
        targetPath: String? = nil
    ) -> HandoffEnvelope {
        HandoffEnvelope(
            kind: kind,
            summary: "Continue the parser migration.",
            filesTouched: ["/tmp/source/Sources/Parser.swift"],
            evidenceRefs: [
                HandoffEvidenceRef(
                    kind: "chat_entry",
                    label: "Use the existing tokenizer",
                    entryID: "entry-1"
                )
            ],
            openQuestions: ["Should the target repo own the shared fixture?"],
            allowedSideEffects: ["read files", "edit files"],
            sourceSessionID: "session-123",
            sourceAnchor: HandoffWorkspaceAnchor(primary: "/tmp/source"),
            targetAnchor: HandoffWorkspaceAnchor(primary: targetPath ?? targetDir.path),
            createdAt: Date(timeIntervalSince1970: 1_777_000_000)
        )
    }
}
