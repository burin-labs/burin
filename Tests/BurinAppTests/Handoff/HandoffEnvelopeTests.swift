import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class HandoffEnvelopeTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-envelope-format-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    func testMessageShowsEverythingItHandsOver() throws {
        let targetDir = tempDir.appendingPathComponent("sibling", isDirectory: true)
        let envelope = HandoffEnvelope(
            summary: "Continue the migration",
            filesTouched: [tempDir.appendingPathComponent("source/App.swift").path],
            evidenceRefs: [HandoffEvidenceRef(kind: "run_record", label: "The last run", path: "/tmp/run.json")],
            sourceSessionID: "session-2",
            sourceAnchor: HandoffWorkspaceAnchor(primary: tempDir.path),
            targetAnchor: HandoffWorkspaceAnchor(primary: targetDir.path)
        )

        let message = envelope.message

        XCTAssertTrue(message.contains("Continue the migration"))
        XCTAssertTrue(message.contains(targetDir.path))
        XCTAssertTrue(message.contains("source/App.swift"))
        XCTAssertTrue(message.contains("- The last run, /tmp/run.json"))
    }

    func testACPValueUsesCloudEnvelopeCodingKeysAndISODate() throws {
        let createdAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-05-25T12:34:56Z"))
        let envelope = HandoffEnvelope(
            summary: "Continue the migration",
            sourceSessionID: "session-2",
            sourceAnchor: HandoffWorkspaceAnchor(primary: tempDir.path),
            targetAnchor: HandoffWorkspaceAnchor(primary: tempDir.appendingPathComponent("target").path),
            createdAt: createdAt
        )

        let object = try XCTUnwrap(try envelope.acpValue().objectValue)

        XCTAssertEqual(object["kind"]?.stringValue, HandoffEnvelope.defaultKind)
        XCTAssertEqual(object["source_session_id"]?.stringValue, "session-2")
        XCTAssertEqual(object["created_at"]?.stringValue, "2026-05-25T12:34:56Z")
        XCTAssertNil(object["sourceSessionID"])
    }

    func testDeepLinkRoundTripsEditorLocation() throws {
        let envelope = HandoffEnvelope(
            summary: "Continue the migration",
            sourceSessionID: "session-2",
            sourceAnchor: HandoffWorkspaceAnchor(primary: tempDir.path),
            targetAnchor: HandoffWorkspaceAnchor(primary: tempDir.path),
            editorLocation: HandoffEditorLocation(
                file: "Sources/App.swift",
                line: 12,
                column: 5,
                selection: HandoffEditorSelection(
                    start: HandoffEditorPosition(line: 12, column: 5),
                    end: HandoffEditorPosition(line: 13, column: 2)
                )
            )
        )

        let decoded = try XCTUnwrap(HandoffEnvelope.decode(fromDeepLink: try envelope.deepLinkURL()))

        XCTAssertEqual(decoded.editorLocation, envelope.editorLocation)
        XCTAssertTrue(decoded.message.contains("Sources/App.swift:12:5"))
    }

    func testEditorLocationReanchorsRelativePathsAndRejectsEscapes() throws {
        let source = tempDir.appendingPathComponent("Sources/App.swift")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "let value = 1\n".write(to: source, atomically: true, encoding: .utf8)
        let anchor = HandoffWorkspaceAnchor(primary: tempDir.path)

        XCTAssertEqual(
            HandoffEditorLocation(file: "Sources/App.swift").resolvedFilePath(in: anchor),
            source.path
        )
        XCTAssertEqual(
            HandoffEditorLocation(file: "Sources/App.swift").resolvedRegularFilePath(in: anchor),
            source.path
        )
        XCTAssertNil(HandoffEditorLocation(file: "/tmp/outside.swift").resolvedFilePath(in: anchor))
        XCTAssertNil(HandoffEditorLocation(file: "../outside.swift").resolvedFilePath(in: anchor))
        XCTAssertNil(HandoffEditorLocation(file: "Sources/Missing.swift").resolvedRegularFilePath(in: anchor))
    }

    func testEditorLocationBuildsNativeSelectionRangesFromOneBasedPositions() {
        let location = HandoffEditorLocation(
            file: "main.swift",
            selection: HandoffEditorSelection(
                start: HandoffEditorPosition(line: 2, column: 1),
                end: HandoffEditorPosition(line: 2, column: 5)
            )
        )

        XCTAssertEqual(location.selectionRanges(in: "alpha\nbeta\ngamma"), [NSRange(location: 6, length: 4)])
        XCTAssertEqual(
            HandoffEditorLocation(file: "main.swift", line: 3, column: 2)
                .selectionRanges(in: "alpha\nbeta\ngamma"),
            [NSRange(location: 12, length: 0)]
        )
    }

    func testEditorLocationBuildsGuiOpenStateFromResolvedFile() throws {
        let source = tempDir.appendingPathComponent("Sources/App.swift")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let contents = "alpha\nbeta\ngamma"
        try contents.write(to: source, atomically: true, encoding: .utf8)

        let location = HandoffEditorLocation(
            file: "Sources/App.swift",
            selection: HandoffEditorSelection(
                start: HandoffEditorPosition(line: 2, column: 1),
                end: HandoffEditorPosition(line: 2, column: 5)
            )
        )

        let openState = try XCTUnwrap(
            location.openState(in: HandoffWorkspaceAnchor(primary: tempDir.path), fileContents: contents)
        )

        XCTAssertEqual(openState.filePath, source.path)
        XCTAssertEqual(openState.line, 2)
        XCTAssertEqual(openState.column, 1)
        XCTAssertEqual(openState.selectionRanges, [NSRange(location: 6, length: 4)])
    }

    func testBuilderUsesScopeAlertAsSummaryAndTargetAnchor() throws {
        let sourceDir = tempDir.appendingPathComponent("source", isDirectory: true)
        let siblingDir = tempDir.appendingPathComponent("sibling", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)
        let siblingFile = siblingDir.appendingPathComponent("Sources/App.swift").path

        let conversation = ConversationManager()
        conversation.projectRoot = sourceDir.path
        conversation.workspace = Workspace(primaryPath: sourceDir.path)
        conversation.chatMode = .agent

        let reminder = ReminderEntry(
            body: "<scope-alert>Read \(siblingFile) before editing.</scope-alert>",
            tags: ["scope-alert"]
        )
        let context = try XCTUnwrap(
            ScopeAlertReminderContext(reminder: reminder, workspace: Workspace(primaryPath: sourceDir.path))
        )

        let envelope = HandoffEnvelopeBuilder.build(
            targetPath: siblingDir.path,
            workspace: Workspace(primaryPath: sourceDir.path),
            conversation: conversation,
            scopeAlert: context
        )

        XCTAssertEqual(envelope.kind, HandoffEnvelope.defaultKind)
        XCTAssertEqual(envelope.sourceAnchor.primary, sourceDir.path)
        XCTAssertEqual(envelope.targetAnchor.primary, siblingDir.path)
        XCTAssertTrue(envelope.summary.contains("Read \(siblingFile)"))
        XCTAssertEqual(envelope.filesTouched, [siblingFile])
        XCTAssertTrue(envelope.allowedSideEffects.contains("edit files"))
    }

    func testBuilderIncludesSelectedEditorLocationRelativeToWorkspace() throws {
        let sourceDir = tempDir.appendingPathComponent("source", isDirectory: true)
        let sourceFile = sourceDir.appendingPathComponent("Sources/App.swift")
        try FileManager.default.createDirectory(
            at: sourceFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "let value = 1\n".write(to: sourceFile, atomically: true, encoding: .utf8)

        let conversation = ConversationManager()
        conversation.projectRoot = sourceDir.path
        conversation.workspace = Workspace(primaryPath: sourceDir.path)

        let envelope = HandoffEnvelopeBuilder.build(
            targetPath: sourceDir.path,
            workspace: Workspace(primaryPath: sourceDir.path),
            conversation: conversation,
            selectedFilePath: sourceFile.path,
            selectedLine: 4,
            selectedColumn: 2
        )

        XCTAssertEqual(envelope.editorLocation?.file, "Sources/App.swift")
        XCTAssertEqual(envelope.editorLocation?.line, 4)
        XCTAssertEqual(envelope.editorLocation?.column, 2)
    }
}
