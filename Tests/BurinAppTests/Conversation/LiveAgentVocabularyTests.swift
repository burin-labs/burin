//
//  LiveAgentVocabularyTests.swift
//  BurinAppTests
//
//  #6669 sites 8 and 10: the live-agent surface. An unclassified runtime banner
//  was re-prefixed and dumped ("Warning: Judge nudged: some_kind: …"), and an
//  untitled artifact took its wire token as its name in the transcript.
//

import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class LiveAgentVocabularyTests: XCTestCase {

    // MARK: - Site 8: the arm nothing classified

    /// The reported shape, now asserted end to end rather than against the
    /// helper that used to clean up after the emitter (#6684). A feedback kind
    /// the closed-switch classifier does not know goes emitter -> banner ->
    /// delegate -> transcript, and the reader gets the guidance and nothing
    /// else. The blind spot declared with #6683 — helper-level, not
    /// delegate-driven — is closed by construction here.
    func testAnUnknownFeedbackKindReachesTheReaderAsGuidanceAlone() throws {
        let event = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("feedback_injected"),
            "sessionId": .string("s1"),
            "feedbackKind": .string("some_future_kind"),
            "content": .string("Stop narrating and author the file.")
        ])))

        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)
        XCTAssertFalse(
            delegate.agentDidReceiveHarnAgentEvent(event),
            "an unknown kind must fall through to the prose arm"
        )
        delegate.agentDidReceiveWarning(try XCTUnwrap(event.bannerMessage))

        let rendered = try XCTUnwrap(drainMainQueue { tree.activePath().last?.entry })
        XCTAssertTrue(rendered.text.contains("Stop narrating and author the file."))
        XCTAssertFalse(rendered.text.contains("some_future_kind"))
        XCTAssertFalse(rendered.text.contains("Judge nudged"))
        XCTAssertFalse(rendered.text.hasPrefix("Warning"))
    }

    /// An ordinary warning keeps every word. This is what the removed
    /// `advisoryBody(from:)` got wrong — it dropped two `": "` segments
    /// unconditionally and would have reduced this to "exit 2". Nothing trims
    /// the generic arm now, so the property holds by construction; the test
    /// stays because "the transcript prints what it was handed" is the
    /// behaviour worth catching a regression in.
    func testAnOrdinaryWarningIsNotTrimmed() throws {
        let raw = "Hook warning: the command failed: exit 2"
        let tree = ConversationTree()
        let delegate = IDEAgentDelegate(tree: tree)
        delegate.agentDidReceiveWarning(raw)

        let rendered = try XCTUnwrap(drainMainQueue { tree.activePath().last?.entry })
        XCTAssertEqual(rendered.text, raw)
    }

    /// Known kinds still take the typed path, so removing the prose classifier
    /// did not quietly demote the advisories that already worked.
    func testKnownKindsStillClassifyToTypedAdvisories() throws {
        for (token, expected) in [
            ("pace_check", RuntimeFeedbackAdvisoryKind.paceCheck),
            ("decisive_write_required", .decisiveWrite),
            ("required_tool_nudge", .requiredToolNudge)
        ] {
            let event = try XCTUnwrap(HarnAgentEventParams(.object([
                "kind": .string("feedback_injected"),
                "sessionId": .string("s1"),
                "feedbackKind": .string(token),
                "content": .string("Converge on the change now.")
            ])))
            XCTAssertEqual(RuntimeFeedbackAdvisoryKind.classify(event: event), expected)

            let tree = ConversationTree()
            let delegate = IDEAgentDelegate(tree: tree)
            XCTAssertTrue(delegate.agentDidReceiveHarnAgentEvent(event))

            let rendered = try XCTUnwrap(drainMainQueue { tree.activePath().last?.entry })
            XCTAssertEqual(rendered.advisoryKind, expected)
            XCTAssertEqual(rendered.text, "Converge on the change now.")
        }
    }

    func testGuidanceNoticeUsesTheAssemblyReceiptOncePerSession() throws {
        let event = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("typed_checkpoint"),
            "sessionId": .string("s1"),
            "checkpoint": .object([
                "schema": .string("burin.context_assembly_receipt.v1"),
                "guidance_files_found": .int(2),
                "guidance_files": .array([
                    .object([
                        "path": .string("AGENTS.md"),
                        "scope": .string("workspace"),
                        "delivered": .bool(true),
                        "truncated": .bool(false)
                    ]),
                    .object([
                        "path": .string("pkg/AGENTS.md"),
                        "scope": .string("scoped"),
                        "delivered": .bool(false),
                        "truncated": .bool(false)
                    ])
                ])
            ])
        ])))
        let tree = ConversationTree()
        let tracker = GuidanceNoticeTracker()
        let delegate = IDEAgentDelegate(tree: tree, guidanceNoticeTracker: tracker)
        XCTAssertTrue(delegate.agentDidReceiveHarnAgentEvent(event))
        XCTAssertTrue(delegate.agentDidReceiveHarnAgentEvent(event))
        // The IDE creates a new delegate for each turn of one conversation.
        let nextTurn = IDEAgentDelegate(tree: tree, guidanceNoticeTracker: tracker)
        XCTAssertTrue(nextTurn.agentDidReceiveHarnAgentEvent(event))
        let entries = drainMainQueue { tree.activePath().map(\.entry) }
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries[0].text.contains("1 file loaded, 1 omitted"))
        XCTAssertTrue(entries[0].text.contains("AGENTS.md (workspace, loaded)"))
        XCTAssertTrue(entries[0].text.contains("pkg/AGENTS.md (scoped, omitted)"))

        let newSession = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("typed_checkpoint"),
            "sessionId": .string("s2"),
            "checkpoint": .object([
                "schema": .string("burin.context_assembly_receipt.v1"),
                "guidance_files_found": .int(1),
                "guidance_files": .array([
                    .object([
                        "path": .string("AGENTS.md"),
                        "scope": .string("workspace"),
                        "delivered": .bool(true),
                        "truncated": .bool(false)
                    ])
                ])
            ])
        ])))
        // An unsaved pane gets a new Harn session ID on every turn; that must
        // not read as a new conversation.
        XCTAssertTrue(nextTurn.agentDidReceiveHarnAgentEvent(newSession))
        XCTAssertEqual(drainMainQueue { tree.activePath().count }, 1)
        // `clearConversation()` resets the tracker for a new transcript.
        tracker.reset()
        let nextConversation = IDEAgentDelegate(tree: tree, guidanceNoticeTracker: tracker)
        XCTAssertTrue(nextConversation.agentDidReceiveHarnAgentEvent(newSession))
        XCTAssertEqual(drainMainQueue { tree.activePath().count }, 2)
    }

    /// The delegate appends from `DispatchQueue.main.async`, so a test has to
    /// let the main queue turn before reading the tree.
    private func drainMainQueue<T>(_ read: @escaping () -> T) -> T {
        let settled = expectation(description: "main queue drained")
        var value: T?
        DispatchQueue.main.async {
            value = read()
            settled.fulfill()
        }
        wait(for: [settled], timeout: 2)
        return value!
    }

    // MARK: - Site 10: what an untitled artifact is called

    func testAnUntitledArtifactIsNamedByItsFamilyNotItsWireToken() {
        let kinds: [ArtifactKind] = [.vegaLite, .mermaid, .table, .file, .unknown("harn-flamegraph-v2")]
        for kind in kinds {
            let label = ArtifactRowLabel.fallbackLabel(for: kind)
            XCTAssertFalse(
                label.contains(kind.rawValue),
                "\(kind.rawValue) named itself by its wire token: \(label)"
            )
            XCTAssertFalse(label.contains("-"), "\(label) looks like a wire token")
            XCTAssertFalse(label.isEmpty)
        }
    }

    /// The paired positive: a titled artifact still uses its own title, so this
    /// is a fallback rule rather than a relabelling.
    func testATitledArtifactKeepsItsTitle() {
        let titled = artifact(kind: .vegaLite, title: "Latency by provider")
        XCTAssertEqual(ArtifactRowLabel.label(for: titled), "Latency by provider")

        let untitled = artifact(kind: .vegaLite, title: nil)
        XCTAssertEqual(
            ArtifactRowLabel.label(for: untitled),
            ArtifactRowLabel.fallbackLabel(for: .vegaLite)
        )

        // A title that is only whitespace is not a title.
        let blank = artifact(kind: .table, title: "   ")
        XCTAssertEqual(ArtifactRowLabel.label(for: blank), ArtifactRowLabel.fallbackLabel(for: .table))
    }

    private func artifact(kind: ArtifactKind, title: String?) -> ArtifactEntry {
        ArtifactEntry(
            artifactId: "artifact-1",
            kind: kind,
            title: title,
            mimeType: "application/json",
            spec: .object([:]),
            fallback: "",
            createdAt: Date()
        )
    }
}
