import XCTest
@testable import BurinCompanionKit

final class CompanionMessageTests: XCTestCase {
    /// One sample of every message case, shared by the tests below.
    static let everyCase: [CompanionMessage] = {
        let page = SketchPage(
            index: 0, width: 800, height: 600, png: Data([0x89, 0x50]),
            strokes: [StrokeSummary(id: "s1", bounds: Rect(x: 1, y: 2, width: 3, height: 4), start: Point(x: 1, y: 2), end: Point(x: 3, y: 4), isClosed: true, pointCount: 12, colorHex: "#000000")],
            recognizedText: [TextRegion(text: "Harn VM", bounds: Rect(x: 0, y: 0, width: 10, height: 5), confidence: 0.9)]
        )
        let target = CompanionTarget(projectID: "/Users/me/burin-code", conversation: .session("session-a"))
        let regionID = UUID(uuidString: "12345678-1234-1234-1234-123456789abc")!
        let queryID = UUID(uuidString: "abcdef12-1234-1234-1234-123456789abc")!
        let intent = WorkIntent(regionID: regionID, revision: 3, mode: .explore)
        let drawing = NotebookDrawing(summary: "Proposed relationship", diagram: RecognizedDiagram(shapes: [], connectors: [], labels: [], unrecognizedStrokeIDs: []))
        return [
            .hello(Hello(deviceName: "iPad")),
            .submit(Submission(id: "w1", note: "split core", projectID: "/Users/me/burin-code", attachments: [
                .sketch(Sketch(pages: [page])),
                .atlasFocus(AtlasFocus(projectName: "burin-code", request: "merge these", nodes: [AtlasNode(id: "Sources/Core", parent: "Sources", kind: .module, label: "Core", files: 3, languages: ["swift"])], edges: [AtlasEdge(from: "Sources/App", to: "Sources/Core", weight: 4)]))
            ])),
            .selectProject(ProjectSelection(projectID: "/Users/me/burin-code")),
            .requestAtlas(AtlasRequest(refresh: true)),
            .projects(ProjectList(projects: [ProjectSummary(id: "/Users/me/burin-code", name: "burin-code", isBusy: true)], selectedID: "/Users/me/burin-code")),
            .atlas(AtlasSnapshot(projectID: "/Users/me/burin-code", state: .building, detail: "Reading imports")),
            .submit(Submission(id: "w2", note: nil, attachments: [.prototypeRequest(PrototypeRequest(pages: [page], previousPrototypeID: "p1"))])),
            .prototypes(PrototypeList(projectID: "/Users/me/burin-code", prototypes: [PrototypeSummary(id: "p1", title: "Checkout", updatedAt: Date(timeIntervalSince1970: 1000))])),
            .prototype(PrototypeArtifact(projectID: "/Users/me/burin-code", id: "p1", title: "Checkout", html: "<!doctype html><title>Checkout</title>", updatedAt: Date(timeIntervalSince1970: 1000))),
            .control(CompanionControl(target: target, action: .answer(questionID: "q", text: "imports"))),
            .control(CompanionControl(target: target, action: .steer("focus on BurinCore"))),
            .control(CompanionControl(target: target, action: .stop)),
            .selectSession(target),
            .interpret(Submission(id: "preview", note: nil, projectID: target.projectID, target: target, attachments: [.sketch(Sketch(pages: [page])), .workIntent(intent)])),
            .illustration(CompanionIllustration(id: "reply", target: target, regionID: regionID, revision: 3, sourceHash: "source", sourceEventIDs: [4], drawing: drawing, model: "mock", costUSD: 0.01)),
            .searchGallery(CompanionGalleryQuery(projectID: target.projectID, text: "ink", id: queryID)),
            .gallery(CompanionGallery(requestID: queryID, projectID: target.projectID, items: [], incomplete: true, error: "Source unavailable")),
            .openWorkItem(CompanionOpenWorkItem(projectID: target.projectID, notebookID: regionID)),
            .taskBound(CompanionTaskBinding(notebookID: regionID, target: target, title: "Drawing", anchors: [])),
            .requestHistory(CompanionHistoryRequest(target: target, beforeID: "entry", id: queryID)),
            .historyPage(CompanionHistoryPage(requestID: queryID, target: target, entries: [], hasMore: false, sourceTruncated: false, error: "Unavailable")),
            .requestRepositoryStatus(.init(target: target, id: queryID)),
            .repositoryStatus(.init(requestID: queryID, target: target, error: "Unreported", observedAt: Date(timeIntervalSince1970: 1000))),
            .sessions(CompanionSessionList(sessions: [.init(target: target, title: "Fix drawing", isRunning: true)], selected: target)),
            .welcome(Welcome(hostName: "mac", workspaceName: "burin-code", issuedSecret: Data([1, 2, 3]))),
            .rejected(Rejection(reason: .pairingDenied, detail: "denied")),
            .transcript(TranscriptSnapshot(projectID: "/Users/me/burin-code", conversationTitle: "Sketches", isRunning: true, entries: [CompanionEntry(id: "e", kind: .tool, text: "read", toolName: "look")])),
            .question(Question(projectID: "/Users/me/burin-code", id: "q", text: "calls or imports?", options: ["calls", "imports"])),
            .questionCleared(QuestionCleared(projectID: "/Users/me/burin-code")),
            .submissionAccepted(SubmissionReceipt(submissionID: "w1")),
            .withdraw(.init(submission: .init(id: "w1", note: "same immutable packet", target: target, attachments: []))),
            .withdrawalReceipt(.init(submissionID: "w1", status: .unresolved, target: target, detail: "Saved input unavailable")),
            .stopReceipt(.init(controlID: queryID, target: target, status: .superseded)),
            .notice(Notice(text: "busy")),
            .pairingStored(PairingStored(stored: true))
        ]
    }()

    /// The IDE and the iPad ship separately, so a frame one encodes must decode
    /// on the other; a bodyless case or a renamed tag breaks pairing silently.
    func testEveryCaseRoundTrips() throws {
        for message in Self.everyCase {
            XCTAssertEqual(try CompanionMessage.decode(message.encoded()), message)
        }
    }

    /// A device shows a project's atlas and prototypes only while it follows
    /// that project, and never drops a frame that is not tied to one. The
    /// scoped set is pinned, so moving a case in or out is a visible change.
    func testOnlyProjectFramesAreGatedByTheFollowedProject() throws {
        var scoped: Set<String> = []
        for message in Self.everyCase {
            let object = try JSONSerialization.jsonObject(with: message.encoded()) as? [String: Any]
            let type = try XCTUnwrap(object?["type"] as? String)
            switch message.projectScope {
            case .project(let id):
                scoped.insert(type)
                XCTAssertTrue(message.admits(followedProjectID: id), type)
                XCTAssertFalse(message.admits(followedProjectID: "/Users/me/other"), type)
                XCTAssertFalse(message.admits(followedProjectID: nil), type)
            case .unscoped:
                XCTAssertTrue(message.admits(followedProjectID: "/Users/me/other"), type)
                XCTAssertTrue(message.admits(followedProjectID: nil), type)
            }
        }
        XCTAssertEqual(scoped, ["atlas", "prototypes", "prototype", "transcript", "question", "question_cleared", "illustration", "gallery", "history_page", "repository_status"])
    }

    /// Page renders travel as images; repeating them in the manifest would
    /// double the frame and send the agent base64 noise.
    func testManifestOmitsPageRenders() {
        let attachment = Attachment.sketch(Sketch(pages: [
            SketchPage(index: 0, width: 1, height: 1, png: Data(repeating: 7, count: 4096), strokes: [], recognizedText: [])
        ]))
        XCTAssertFalse(attachment.manifestJSON().contains("png"))
        XCTAssertEqual(Submission(id: "w", note: nil, attachments: [attachment]).images.count, 1)
    }

    /// The bubble shows each attachment and then the person's note.
    func testSummaryListsAttachmentsThenNote() {
        let focus = AtlasFocus(projectName: nil, request: nil, nodes: ["A", "B", "C", "D"].map { AtlasNode(id: $0, parent: ".", kind: .module, label: $0, files: 1, languages: []) }, edges: [])
        let submission = Submission(id: "w", note: "simplify", attachments: [.atlasFocus(focus)])
        XCTAssertEqual(submission.summary, "🗺 From the atlas: A, B, C and 1 more\n\nsimplify")
    }
}
