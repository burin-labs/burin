import Foundation
import AppKit
import BurinCompanionKit
import BurinCore
import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class CompanionNotebookTests: XCTestCase {
    func testSavedInputReconstructsTheExactDrawingAndRejectsMissingImage() throws {
        let target = CompanionTarget(projectID: "/project", conversation: .session("saved"))
        let page = SketchPage(index: 0, width: 800, height: 520, png: Data([1, 2, 3]), strokes: [], recognizedText: [])
        let intent = WorkIntent(regionID: UUID(), revision: 4, mode: .execute)
        let attachments: [Attachment] = [.sketch(Sketch(pages: [page])), .workIntent(intent)]
        let resources = attachments.map { CompanionBridge.contentBlock(for: $0, submissionID: "request") }
        let image = HarnValue.dict(["type": .string("image"), "base64": .string(page.png.base64EncodedString())])
        let source = UserTurnContent(prompt: "Preserve this", attachments: [image] + resources)
        let restored = try XCTUnwrap(CompanionNotebookService.submission(from: source, target: target, id: "request"))
        XCTAssertEqual(restored.attachments, attachments)
        XCTAssertEqual(restored.images, [page.png])
        XCTAssertEqual(restored.target, target)
        XCTAssertThrowsError(try CompanionNotebookService.submission(from: UserTurnContent(prompt: "Preserve this", attachments: resources), target: target, id: "request"))
        XCTAssertNil(try CompanionNotebookService.submission(from: UserTurnContent(prompt: "a drawing mentioned in prose"), target: target, id: "request"))
    }

    private func liveManager() async throws -> ConversationManager {
        guard let root = ProcessInfo.processInfo.environment["BURIN_DRAW_PROBE_PROJECT"],
              let model = ProcessInfo.processInfo.environment["BURIN_DRAW_PROBE_MODEL"] else {
            throw XCTSkip("Live product qualification runs with an explicit project and catalog model.")
        }
        try NotebookProbe.prepareHostedInference(project: URL(fileURLWithPath: root))
        await NotebookProbe.preserveModelSelection(in: self)
        let defaults = TestUserDefaults.suite("CompanionNotebookLive-\(UUID().uuidString)")!
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        manager.configure(apiKey: "", projectRoot: root)
        addTeardownBlock { @MainActor in manager.workspaceRuntime.retire() }
        try await NotebookProbe.selectOpenAIModel(model, for: manager)
        XCTAssertNotNil(SecretsManager.shared.loadedDotEnv(projectRoot: root)["OPENAI_API_KEY"], "the owning file precedence must find the configured project key")
        let route = await HarnLLMEnvironment.resolve(providerName: "openai", modelName: model, projectRoot: root)
        XCTAssertNotEqual(route.route.supply, .unavailable, route.route.explanation)
        XCTAssertNotNil(route.environment["OPENAI_API_KEY"], "an opaque credential grant must reach the native one-shot runtime")
        return manager
    }

    func testLiveNativeGalleryReturnsKnownIssue() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let expectedIssueURL = env["BURIN_DRAW_EXPECTED_ISSUE_URL"],
              let issueNumber = URL(string: expectedIssueURL)?.lastPathComponent, !issueNumber.isEmpty else {
            throw XCTSkip("Gallery qualification requires a known published issue URL.")
        }
        let manager = try await liveManager()
        let root = manager.projectRoot
        let workspaces = CompanionWorkspaces()
        workspaces.register(manager)
        let phrase = env["BURIN_DRAW_EXPECTED_ISSUE_PHRASE"].map { [$0] } ?? []
        for query in [issueNumber] + phrase {
            let gallery = await CompanionGalleryService.search(.init(projectID: root, text: query), workspaces: workspaces)
            XCTAssertNil(gallery.error, gallery.error ?? "")
            let issue = try XCTUnwrap(gallery.items.first { $0.provider == "github" && $0.sourceURL == expectedIssueURL }, "The actual connector must return the known source for \(query).")
            if ProcessInfo.processInfo.environment["BURIN_DRAW_EXPECTED_PR_URL"] != nil {
                XCTAssertEqual(issue.state, .inFlight, "An open PR referencing the issue must appear as work already in progress.")
            }
        }
        let absent = await CompanionGalleryService.search(.init(projectID: root, text: "draw-absent-\(UUID().uuidString)"), workspaces: workspaces)
        XCTAssertNil(absent.error, absent.error ?? "")
        XCTAssertFalse(absent.incomplete)
        XCTAssertTrue(absent.items.isEmpty, "An unmatched phrase must not fall back to unrelated work.")
    }

    func testLiveNativeRepositoryEvidenceReturnsTheActualPullRequest() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let expectedURL = env["BURIN_DRAW_EXPECTED_PR_URL"],
              let expectedHead = env["BURIN_DRAW_EXPECTED_PR_HEAD"] else {
            throw XCTSkip("Repository qualification requires an actual published PR and commit.")
        }
        let manager = try await liveManager()
        let request = CompanionRepositoryRequest(target: manager.companionTarget)
        let status = await CompanionRepositoryService.read(request, conversation: manager)
        XCTAssertNil(status.error, status.error ?? "")
        XCTAssertEqual(status.requestID, request.id)
        XCTAssertEqual(status.target, request.target)
        // The expected PR URL (https://github.com/<owner>/<repo>/pull/<n>) names the repository.
        let expectedRepository = try XCTUnwrap(URL(string: expectedURL)).pathComponents.dropFirst().prefix(2).joined(separator: "/")
        XCTAssertEqual(status.repository, expectedRepository)
        XCTAssertEqual(status.headSHA, expectedHead)
        let pull = try XCTUnwrap(status.pullRequests.first { $0.url == expectedURL })
        XCTAssertEqual(pull.headSHA, expectedHead)
        let checks = try XCTUnwrap(status.checks)
        XCTAssertGreaterThan(checks.observed, 0, "Missing checks cannot qualify as a measured result.")
        XCTAssertFalse(checks.incomplete)
        let output = URL(fileURLWithPath: manager.projectRoot).appendingPathComponent(".burin/draw-qualification")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try JSONEncoder().encode(status).write(to: output.appendingPathComponent("repository-evidence.json"))
        FileHandle.standardError.write(Data("Repository qualification: PR=\(pull.url), head=\(pull.headSHA), observed=\(checks.observed), pending=\(checks.pending), failing=\(checks.failingNames)\n".utf8))
    }

    func testLiveNativeDrawingUsesArrowDirectionWithIdenticalText() async throws {
        let manager = try await liveManager()
        let root = manager.projectRoot
        let output = URL(fileURLWithPath: root).appendingPathComponent(".burin/draw-qualification/geometry-\(UUID())")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var totalCost = 0.0
        var callsWithCost = 0
        var correct = 0
        for trial in 0..<5 {
            for reversed in [false, true] {
                let png = try NotebookProbe.arrowImage(reversed: reversed)
                let submission = Submission(id: UUID().uuidString, note: "Preserve the two exact labels Original ink and Saved turn. Return the one directed relationship shown by the arrow in the image. Determine its direction from the arrowhead, not from these words.", projectID: root, target: manager.companionTarget, attachments: [.sketch(Sketch(pages: [.init(index: 0, width: 800, height: 520, png: png, strokes: [], recognizedText: [.init(text: "Original ink", bounds: .init(x: 80, y: 210, width: 240, height: 120), confidence: 1), .init(text: "Saved turn", bounds: .init(x: 480, y: 210, width: 240, height: 120), confidence: 1)])])), .workIntent(.init(regionID: UUID(), revision: 1, mode: .explore))])
                let reply = try await CompanionNotebookService.draw(submission: submission, conversation: manager)
                try reply.drawing.validate()
                XCTAssertFalse(reply.model.isEmpty)
                XCTAssertNil(reply.evidence, "interpretation alone is no verification evidence")
                let labels = reply.drawing.diagram.labels
                let original = try XCTUnwrap(labels.first { $0.text.lowercased() == "original ink" }?.shapeID)
                let saved = try XCTUnwrap(labels.first { $0.text.lowercased() == "saved turn" }?.shapeID)
                let expectedFrom = reversed ? saved : original
                let expectedTo = reversed ? original : saved
                let reached = NotebookProbe.hasSingleDirectedEdge(reply.drawing.diagram, from: expectedFrom, to: expectedTo)
                XCTAssertTrue(reached, "trial \(trial), reversed=\(reversed): actual geometry must determine the directed edge")
                if reached { correct += 1 }
                if let cost = reply.costUSD { totalCost += cost; callsWithCost += 1 }
                let name = "trial-\(trial)-\(reversed ? "left" : "right")"
                try png.write(to: output.appendingPathComponent("\(name).png"))
                try JSONEncoder().encode(reply).write(to: output.appendingPathComponent("\(name).json"))
            }
        }
        FileHandle.standardError.write(Data("Geometry qualification: \(correct)/10 directed edges, 5 paired trials, costUSDObserved=\(totalCost), callsWithCost=\(callsWithCost)/10, evidence=\(output.path)\n".utf8))
    }

    func testDirectionGraderRejectsValidDrawingsWithWrongOrAmbiguousArrows() throws {
        let shapes = [
            DiagramShape(id: "source", kind: .rectangle, bounds: .init(x: 40, y: 40, width: 80, height: 80), strokeIDs: []),
            DiagramShape(id: "destination", kind: .rectangle, bounds: .init(x: 240, y: 40, width: 80, height: 80), strokeIDs: [])
        ]
        let edge = DiagramConnector(id: "edge", fromShapeID: "source", toShapeID: "destination", points: [.init(x: 120, y: 80), .init(x: 240, y: 80)], arrowheadAtStart: false, arrowheadAtEnd: true, strokeIDs: [])
        var diagram = RecognizedDiagram(shapes: shapes, connectors: [edge], labels: [], unrecognizedStrokeIDs: [])
        for sample in [
            (start: false, end: true, forward: true, backward: false),
            (start: true, end: false, forward: false, backward: true),
            (start: false, end: false, forward: false, backward: false),
            (start: true, end: true, forward: false, backward: false)
        ] {
            diagram.connectors[0].arrowheadAtStart = sample.start
            diagram.connectors[0].arrowheadAtEnd = sample.end
            try NotebookDrawing(summary: "A valid diagram", diagram: diagram).validate()
            XCTAssertEqual(NotebookProbe.hasSingleDirectedEdge(diagram, from: "source", to: "destination"), sample.forward)
            XCTAssertEqual(NotebookProbe.hasSingleDirectedEdge(diagram, from: "destination", to: "source"), sample.backward)
        }
        diagram.connectors = [edge]
        diagram.connectors[0].toShapeID = nil
        try NotebookDrawing(summary: "An unbound endpoint", diagram: diagram).validate()
        XCTAssertFalse(NotebookProbe.hasSingleDirectedEdge(diagram, from: "source", to: "destination"))
        var extra = edge
        extra.id = "extra"
        diagram.connectors = [edge, extra]
        try NotebookDrawing(summary: "Two edges", diagram: diagram).validate()
        XCTAssertFalse(NotebookProbe.hasSingleDirectedEdge(diagram, from: "source", to: "destination"))
    }

}

@MainActor
enum NotebookProbe {
    static func prepareHostedInference(project: URL) throws {
        let root = project.resolvingSymlinksInPath().path
        guard let home = ProcessInfo.processInfo.environment["BURIN_HOME"],
              URL(fileURLWithPath: home).resolvingSymlinksInPath().path.hasPrefix(root + "/") else {
            throw XCTSkip("Live qualification requires BURIN_HOME inside its isolated project.")
        }
        try PrivacyProfile.update {
            $0.inferenceReach = .anyHosted
            $0.allowTrainingDiscounts = false
        }
    }

    static func selectOpenAIModel(_ model: String, for manager: ConversationManager) async throws {
        let registry = ModelRegistry.shared
        await registry.waitForSelection()
        let selected = try XCTUnwrap(registry.model(id: model, provider: .openai))
        guard registry.selectModel(selected) else {
            throw NSError(domain: "NotebookQualification", code: 2, userInfo: [NSLocalizedDescriptionKey: registry.selectionRefusal?.message ?? "Model selection refused"])
        }
        await registry.waitForSelection()
        guard registry.selectedModelId == model, registry.selectedProvider == .openai else {
            throw NSError(domain: "NotebookQualification", code: 2, userInfo: [NSLocalizedDescriptionKey: registry.selectionFallbackReason ?? "The catalog did not select the requested model"])
        }
        manager.updateProviderInfo()
    }

    static func preserveModelSelection(in test: XCTestCase) async {
        let registry = ModelRegistry.shared
        await registry.waitForSelection()
        let model = registry.selectedModel
        let effort = registry.selectedReasoningEffort
        let automatic = registry.selectionPreference == .automatic
        test.addTeardownBlock { @MainActor in
            if automatic {
                _ = await registry.selectAutomatic()
            } else {
                _ = registry.selectModel(model, reasoningEffort: effort)
                await registry.waitForSelection()
            }
        }
    }

    static func hasSingleDirectedEdge(_ diagram: RecognizedDiagram, from source: String, to destination: String) -> Bool {
        guard diagram.connectors.count == 1, let edge = diagram.connectors.first, source != destination else { return false }
        switch (edge.arrowheadAtStart, edge.arrowheadAtEnd) {
        case (false, true): return edge.fromShapeID == source && edge.toShapeID == destination
        case (true, false): return edge.toShapeID == source && edge.fromShapeID == destination
        default: return false
        }
    }

    static func arrowImage(reversed: Bool) throws -> Data {
        let image = NSImage(size: NSSize(width: 800, height: 520))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 800, height: 520).fill()
        NSColor.black.setStroke()
        for x in [CGFloat(80), CGFloat(480)] {
            let box = NSBezierPath(rect: NSRect(x: x, y: 210, width: 240, height: 120))
            box.lineWidth = 4
            box.stroke()
        }
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 320, y: 270)); arrow.line(to: NSPoint(x: 480, y: 270))
        let tip: CGFloat = reversed ? 320 : 480
        let wing: CGFloat = reversed ? 338 : 462
        arrow.move(to: NSPoint(x: wing, y: 282)); arrow.line(to: NSPoint(x: tip, y: 270)); arrow.line(to: NSPoint(x: wing, y: 258))
        arrow.lineWidth = 4; arrow.stroke()
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 25), .foregroundColor: NSColor.black]
        ("Original ink" as NSString).draw(at: NSPoint(x: 110, y: 255), withAttributes: style)
        ("Saved turn" as NSString).draw(at: NSPoint(x: 515, y: 255), withAttributes: style)
        image.unlockFocus()
        return try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
    }
}
