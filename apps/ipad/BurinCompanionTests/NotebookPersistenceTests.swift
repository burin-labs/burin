import BurinCompanionKit
import PencilKit
import SwiftUI
import XCTest
@testable import BurinCompanion

@MainActor
final class NotebookPersistenceTests: XCTestCase {
    func testSamplePreviewLeavesExistingAuthoredInkAndNotesUntouched() async throws {
        let url = try storeURL()
        let authored = SketchLibrary(url: url)
        let region = try XCTUnwrap(authored.selected.regions.first)
        authored.updateRegion(documentID: authored.selectedID, regionID: region.id, drawing: SampleDrawing.make(), note: "Preserve this authored note")
        try await authored.flush()
        let before = try Data(contentsOf: url)
        XCTAssertFalse(before.isEmpty)

        let previous = UserDefaults.standard.object(forKey: "BurinSampleDiagram")
        UserDefaults.standard.set(true, forKey: "BurinSampleDiagram")
        defer { UserDefaults.standard.set(previous, forKey: "BurinSampleDiagram") }
        let preview = CompanionPreview.makeLibrary(at: url)
        XCTAssertNotEqual(preview.selectedID, authored.selectedID)
        XCTAssertNil(preview.selected.target)
        XCTAssertFalse(preview.selected.automaticCorrections)
        XCTAssertTrue(preview.outbox.isEmpty)
        XCTAssertFalse(try preview.drawing(for: XCTUnwrap(preview.selected.regions.first)).strokes.isEmpty)
        try await preview.flush()
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testRenderQualifiedModelRepliesWithTheProductDiagramView() throws {
        guard let path = ProcessInfo.processInfo.environment["BURIN_DRAW_RENDER_DIRECTORY"] else {
            throw XCTSkip("Rendering qualification requires retained live model replies.")
        }
        let directory = URL(fileURLWithPath: path)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let expected = Set((0..<5).flatMap { ["trial-\($0)-left.json", "trial-\($0)-right.json"] })
        XCTAssertEqual(Set(files.map(\.lastPathComponent)), expected, "Render every retained paired reply.")
        for file in files {
            let reply = try JSONDecoder().decode(CompanionIllustration.self, from: Data(contentsOf: file))
            try reply.drawing.validate()
            XCTAssertFalse(reply.model.isEmpty)
            let view = DiagramView(diagram: reply.drawing.diagram, strokes: [], onShowInk: {}, showControls: false)
                .frame(width: 800, height: 520)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.uiImage)
            let png = try XCTUnwrap(image.pngData())
            XCTAssertGreaterThan(png.count, 1000)
            try png.write(to: file.deletingPathExtension().appendingPathExtension("rendered.png"))
        }
    }

    private func storeURL() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NotebookPersistenceTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("sketches.json")
    }

    func testNewTaskBindsTheExistingUnassignedDrawingAndKeepsItsInkThroughReopen() async throws {
        let url = try storeURL()
        let library = SketchLibrary(url: url)
        let notebookID = library.selectedID
        let regionID = try XCTUnwrap(library.selected.regions.first?.id)
        let ink = SampleDrawing.make()
        XCTAssertFalse(ink.strokes.isEmpty)
        library.updateRegion(documentID: notebookID, regionID: regionID, drawing: ink, note: "Keep my first drawing")
        let originalBytes = try XCTUnwrap(library.selected.regions.first?.ink)
        let session = CompanionSession(library: library)
        session.link = .connected(host: "fixture", workspace: nil)
        session.projects = .init(projects: [], selectedID: "/trial")
        let request = try XCTUnwrap(session.newTask())
        XCTAssertEqual(request.notebookID, notebookID)
        XCTAssertEqual(library.selectedID, notebookID)
        XCTAssertEqual(library.sketches.count, 1)
        XCTAssertTrue(session.isAwaitingBinding(for: notebookID))
        let target = CompanionTarget(projectID: "/trial", conversation: .draft(UUID()))
        let host = CompanionSession.Host(name: "fixture", endpoint: .hostPort(host: "127.0.0.1", port: 9))
        session.receive(.taskBound(.init(notebookID: notebookID, target: target, title: "Drawing trial", anchors: [], requestID: request.id)), host: host)
        XCTAssertEqual(library.selected.target, target)
        XCTAssertFalse(session.isAwaitingBinding(for: notebookID))
        try await library.flush()
        let reopened = SketchLibrary(url: url)
        XCTAssertEqual(reopened.selected.id, notebookID)
        XCTAssertEqual(reopened.selected.target, target)
        let region = try XCTUnwrap(reopened.selected.regions.first)
        XCTAssertEqual(region.id, regionID)
        XCTAssertEqual(region.note, "Keep my first drawing")
        let asset = try XCTUnwrap(region.inkAsset)
        XCTAssertEqual(try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent("sketch-assets/\(asset)")), originalBytes)
        XCTAssertEqual(try reopened.drawing(for: region).strokes.count, ink.strokes.count)
    }

    func testNewTaskFromABoundNotebookCreatesSeparatePaperWithoutReassigningTheOriginal() async throws {
        let url = try storeURL()
        let library = SketchLibrary(url: url)
        let original = library.selectedID
        let target = CompanionTarget(projectID: "/trial", conversation: .session("existing"))
        let session = CompanionSession(library: library)
        session.link = .connected(host: "fixture", workspace: nil)
        XCTAssertNil(session.newTask(), "an absent project must not create a notebook or a request")
        XCTAssertEqual(library.sketches.count, 1)
        library.bind(original, to: target)
        session.projects = .init(projects: [], selectedID: "/trial")
        let request = try XCTUnwrap(session.newTask())
        XCTAssertNotEqual(request.notebookID, original)
        XCTAssertEqual(request.notebookID, library.selectedID)
        XCTAssertEqual(library.sketches.count, 2)
        XCTAssertEqual(library.sketches.first { $0.id == original }?.target, target)
    }

    func testOfflineTaskSetupDoesNotCreatePaperOrLeaveABindingPending() throws {
        let library = SketchLibrary(url: try storeURL())
        let notebookID = library.selectedID
        library.bind(notebookID, to: .init(projectID: "/trial", conversation: .draft(UUID())))
        let session = CompanionSession(library: library)
        session.projects = .init(projects: [], selectedID: "/trial")
        session.link = .reconnecting("fixture")
        XCTAssertNil(session.newTask())
        XCTAssertEqual(library.selectedID, notebookID)
        XCTAssertEqual(library.sketches.count, 1)
        XCTAssertNil(session.openWorkItem(nil, notebookID: notebookID))
        XCTAssertFalse(session.isAwaitingBinding(for: notebookID))
        XCTAssertNotNil(session.notice)
    }

    func testReconnectDropsAnObsoleteBindingAndIgnoresItsLateReply() throws {
        let library = SketchLibrary(url: try storeURL())
        let notebookID = library.selectedID
        let session = CompanionSession(library: library)
        session.link = .connected(host: "fixture", workspace: nil)
        session.projects = .init(projects: [], selectedID: "/trial")
        let request = try XCTUnwrap(session.newTask())
        XCTAssertTrue(session.isAwaitingBinding(for: notebookID))
        session.reconnect()
        XCTAssertFalse(session.isAwaitingBinding(for: notebookID))
        let host = CompanionSession.Host(name: "fixture", endpoint: .hostPort(host: "127.0.0.1", port: 9))
        let staleTarget = CompanionTarget(projectID: "/trial", conversation: .draft(UUID()))
        session.receive(.taskBound(.init(notebookID: notebookID, target: staleTarget, title: "Obsolete", anchors: [], requestID: request.id)), host: host)
        XCTAssertNil(library.selected.target)
        XCTAssertEqual(library.selectedID, notebookID)
        XCTAssertEqual(library.sketches.count, 1)
    }

    func testReusingAnUnsentNotebookAfterRestartKeepsItsOriginalInkAndIdentity() async throws {
        let url = try storeURL()
        let library = SketchLibrary(url: url)
        let notebookID = library.selectedID
        let regionID = library.selected.regions[0].id
        let oldTarget = CompanionTarget(projectID: "/trial", conversation: .draft(UUID()))
        library.bind(notebookID, to: oldTarget)
        library.updateRegion(documentID: notebookID, regionID: regionID, drawing: SampleDrawing.make(), note: "Keep this drawing")
        let originalInk = try XCTUnwrap(library.selected.regions[0].ink)
        try await library.flush()
        let reopened = SketchLibrary(url: url)
        let session = CompanionSession(library: reopened)
        session.link = .connected(host: "fixture", workspace: nil)
        session.projects = .init(projects: [], selectedID: "/trial")
        XCTAssertTrue(session.sessions.sessions.isEmpty, "the old draft is absent after the Mac restarts")
        session.notice = "That task is unavailable."
        XCTAssertTrue(session.canReuseNotebookForNewTask)
        let request = try XCTUnwrap(session.newTask(reusingNotebook: true))
        XCTAssertEqual(request.notebookID, notebookID)
        XCTAssertFalse(session.canReuseNotebookForNewTask, "do not issue another binding while this one is pending")
        let newTarget = CompanionTarget(projectID: "/trial", conversation: .draft(UUID()))
        let host = CompanionSession.Host(name: "fixture", endpoint: .hostPort(host: "127.0.0.1", port: 9))
        session.receive(.taskBound(.init(notebookID: notebookID, target: newTarget, title: "Recovered drawing", anchors: [], requestID: request.id)), host: host)
        XCTAssertNil(session.notice, "successful recovery clears the old unavailable notice")
        try await reopened.flush()
        let recovered = SketchLibrary(url: url)
        XCTAssertEqual(recovered.sketches.count, 1)
        XCTAssertEqual(recovered.selectedID, notebookID)
        XCTAssertEqual(recovered.selected.target, newTarget)
        XCTAssertEqual(recovered.selected.regions[0].id, regionID)
        XCTAssertEqual(recovered.selected.regions[0].note, "Keep this drawing")
        let asset = try XCTUnwrap(recovered.selected.regions[0].inkAsset)
        XCTAssertEqual(try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent("sketch-assets/\(asset)")), originalInk)
    }

    func testQueuedOrAcceptedWorkCannotMoveToAnotherTaskEvenAfterABindingWasRequested() async throws {
        let library = SketchLibrary(url: try storeURL())
        let notebookID = library.selectedID
        let oldTarget = CompanionTarget(projectID: "/trial", conversation: .draft(UUID()))
        library.bind(notebookID, to: oldTarget)
        let session = CompanionSession(library: library)
        session.link = .connected(host: "fixture", workspace: nil)
        session.projects = .init(projects: [], selectedID: "/trial")
        let bindingRequest = try XCTUnwrap(session.newTask(reusingNotebook: true))
        let submission = Submission(id: UUID().uuidString, note: "already queued", target: oldTarget, attachments: [])
        try await library.retain(.init(submission: submission, sourceID: notebookID.uuidString))
        let host = CompanionSession.Host(name: "fixture", endpoint: .hostPort(host: "127.0.0.1", port: 9))
        let newTarget = CompanionTarget(projectID: "/trial", conversation: .draft(UUID()))
        session.receive(.taskBound(.init(notebookID: notebookID, target: newTarget, title: "Must not move", anchors: [], requestID: bindingRequest.id)), host: host)
        XCTAssertEqual(library.selected.target, oldTarget)
        XCTAssertEqual(library.outbox.map(\.submission), [submission])
        XCTAssertFalse(session.isAwaitingBinding(for: notebookID), "a refused late binding must not leave recovery permanently pending")
        XCTAssertFalse(session.canReuseNotebookForNewTask)
        XCTAssertNil(session.newTask(reusingNotebook: true))
        try await library.removeRequest(submission.id, accepted: true, acceptedTarget: oldTarget)
        XCTAssertTrue(library.outbox.isEmpty)
        XCTAssertNotNil(library.selected.sentAt)
        XCTAssertFalse(session.canReuseNotebookForNewTask)
        XCTAssertNil(session.newTask(reusingNotebook: true))
        XCTAssertEqual(library.sketches.count, 1)
    }

    func testRelaunchKeepsInkTargetAndImmutableOutboxThenCanonicalReceiptPreservesLaterInk() async throws {
        let url = try storeURL()
        let library = SketchLibrary(url: url)
        let documentID = library.selectedID
        let regionID = try XCTUnwrap(library.selected.regions.first?.id)
        let target = CompanionTarget(projectID: "/project-a", conversation: .draft(UUID()))
        library.bind(documentID, to: target)
        let original = SampleDrawing.make()
        library.updateRegion(documentID: documentID, regionID: regionID, drawing: original, note: "Keep this arrow")
        let revision = try XCTUnwrap(library.selected.regions.first?.revision)
        let submission = Submission(id: UUID().uuidString, note: "Keep this arrow", target: target, attachments: [.workIntent(.init(regionID: regionID, revision: revision, mode: .execute))])
        try await library.retain(.init(submission: submission, sourceID: documentID.uuidString, ink: original.dataRepresentation()))
        let later = original.transformed(using: CGAffineTransform(translationX: 20, y: 40))
        library.updateRegion(documentID: documentID, regionID: regionID, drawing: later, note: "Changed while admitting")
        try await library.flush()

        let reopened = SketchLibrary(url: url)
        XCTAssertEqual(reopened.selected.target, target)
        XCTAssertEqual(reopened.outbox.map(\.submission), [submission])
        XCTAssertEqual(try reopened.drawing(for: reopened.selected.regions[0]).bounds, later.bounds)
        let laterAsset = try XCTUnwrap(reopened.selected.regions[0].inkAsset)
        XCTAssertEqual(try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent("sketch-assets/\(laterAsset)")), later.dataRepresentation(), "stored authored bytes stay exact")
        XCTAssertNil(reopened.selected.regions[0].ink, "the manifest pages ink assets in, not live drawings")
        let canonical = CompanionTarget(projectID: "/project-a", conversation: .session("canonical-a"))
        try await reopened.removeRequest(submission.id, accepted: true, acceptedTarget: canonical)
        let committed = SketchLibrary(url: url)
        XCTAssertTrue(committed.outbox.isEmpty)
        XCTAssertEqual(committed.selected.target, canonical)
        XCTAssertEqual(try committed.drawing(for: committed.selected.regions[0]).bounds, original.bounds)
        let originalAsset = try XCTUnwrap(committed.selected.regions[0].inkAsset)
        XCTAssertEqual(try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent("sketch-assets/\(originalAsset)")), original.dataRepresentation())
        XCTAssertTrue(committed.selected.regions[0].committed)
        let continuation = try XCTUnwrap(committed.selected.regions.first { $0.parentRegionID == regionID })
        XCTAssertFalse(continuation.committed)
        XCTAssertEqual(try committed.drawing(for: continuation).bounds, later.bounds)
    }

    func testSameRequestIdentityWithDifferentBytesIsRefusedAndMissingOrChangedInkIsNeverRegenerated() async throws {
        let url = try storeURL()
        let library = SketchLibrary(url: url)
        let region = library.selected.regions[0]
        library.updateRegion(documentID: library.selectedID, regionID: region.id, drawing: SampleDrawing.make(), note: "original")
        var request = Submission(id: UUID().uuidString, note: "first", target: .init(projectID: "/a", conversation: .session("s")), attachments: [])
        try await library.retain(.init(submission: request, sourceID: library.selectedID.uuidString))
        request.note = "conflicting bytes"
        do {
            try await library.retain(.init(submission: request, sourceID: library.selectedID.uuidString))
            XCTFail("different bytes under one identity must refuse")
        } catch { }
        let saved = SketchLibrary(url: url)
        XCTAssertEqual(saved.outbox.first?.submission.note, "first")
        let asset = try XCTUnwrap(saved.selected.regions[0].inkAsset)
        let path = url.deletingLastPathComponent().appendingPathComponent("sketch-assets/\(asset)")
        let calibrated = try saved.drawing(for: saved.selected.regions[0])
        XCTAssertFalse(calibrated.strokes.isEmpty, "a known nonempty read calibrates the integrity path")
        try Data("changed bytes".utf8).write(to: path)
        XCTAssertThrowsError(try saved.drawing(for: saved.selected.regions[0]))
        try FileManager.default.removeItem(at: path)
        XCTAssertThrowsError(try saved.drawing(for: saved.selected.regions[0]))
    }

    func testLongNotebookStoresAssetReferencesAndLoadsOnlyRequestedRegions() async throws {
        let url = try storeURL()
        let library = SketchLibrary(url: url)
        let id = library.selectedID
        for _ in 0..<100 { library.addRegion(documentID: id) }
        for (index, region) in library.selected.regions.enumerated() {
            library.updateRegion(documentID: id, regionID: region.id, drawing: SampleDrawing.make().transformed(using: .init(translationX: CGFloat(index), y: 0)), note: "Region \(index)")
        }
        try await library.flush()
        let reopened = SketchLibrary(url: url)
        XCTAssertEqual(reopened.selected.regions.count, 101)
        XCTAssertTrue(reopened.selected.regions.allSatisfy { $0.ink == nil && $0.inkAsset != nil })
        XCTAssertFalse(try reopened.drawing(for: reopened.selected.regions[0]).strokes.isEmpty)
        XCTAssertFalse(try reopened.drawing(for: reopened.selected.regions[100]).strokes.isEmpty)
    }

    func testStopSurvivesRelaunchAndLateAcceptanceUntilWithdrawalIsResolved() async throws {
        let url = try storeURL()
        let library = SketchLibrary(url: url)
        let sourceID = library.selectedID.uuidString
        let draft = CompanionTarget(projectID: "/project-a", conversation: .draft(UUID()))
        let request = Submission(id: UUID().uuidString, note: "immutable request", target: draft, attachments: [])
        try await library.retain(.init(submission: request, sourceID: sourceID))
        try await library.markTransmissionAttempted(request.id)
        try await library.requestCancellation([request.id])
        let reopened = SketchLibrary(url: url)
        XCTAssertEqual(reopened.outbox.first?.cancellationRequested, true)
        XCTAssertEqual(reopened.outbox.first?.submission, request)
        let canonical = CompanionTarget(projectID: draft.projectID, conversation: .session("accepted-session"))
        try await reopened.removeRequest(request.id, accepted: true, acceptedTarget: canonical)
        let accepted = SketchLibrary(url: url)
        XCTAssertEqual(accepted.outbox.count, 1, "late acceptance cannot discard durable Stop")
        XCTAssertEqual(accepted.outbox.first?.submission.target, draft, "request bytes remain immutable")
        XCTAssertEqual(accepted.outbox.first?.acceptedTarget, canonical)
        XCTAssertEqual(accepted.outbox.first?.cancellationRequested, true)
        try await accepted.resolveWithdrawal(request.id)
        XCTAssertTrue(SketchLibrary(url: url).outbox.isEmpty)
    }

    func testTaskSelectionReusesItsNotebookAndCannotRetargetQueuedOrAcceptedInk() async throws {
        let library = SketchLibrary(url: try storeURL())
        let originalID = library.selectedID
        let first = CompanionTarget(projectID: "/a", conversation: .draft(UUID()))
        let second = CompanionTarget(projectID: "/a", conversation: .draft(UUID()))
        library.bind(originalID, to: first)
        let request = Submission(id: UUID().uuidString, note: "keep the first task", target: first, attachments: [])
        try await library.retain(.init(submission: request, sourceID: originalID.uuidString))
        library.bind(originalID, to: second)
        library.apply(.init(notebookID: originalID, target: second, title: "late binding", anchors: []))
        XCTAssertEqual(library.selected.target, first)
        let other = library.openNotebook(for: second)
        XCTAssertNotEqual(other.id, originalID)
        XCTAssertEqual(library.openNotebook(for: first).id, originalID)
        let canonical = CompanionTarget(projectID: "/a", conversation: .session("canonical"))
        try await library.removeRequest(request.id, accepted: true, acceptedTarget: canonical)
        library.bind(originalID, to: second)
        XCTAssertEqual(library.selected.target, canonical)
        XCTAssertEqual(library.openNotebook(for: canonical, notebookID: originalID).id, originalID)
    }

    func testNeverTransmittedWorkCancelsLocallyAndOfflineStopKeepsTheObservedExecution() async throws {
        let url = try storeURL()
        let library = SketchLibrary(url: url)
        let target = CompanionTarget(projectID: "/a", conversation: .session("saved"))
        let request = Submission(id: UUID().uuidString, note: "unsent", target: target, attachments: [])
        try await library.retain(.init(submission: request, sourceID: library.selectedID.uuidString))
        XCTAssertEqual(library.outbox.first?.transmissionAttempted, false, "known never-opened window calibrates local cancellation")
        try await library.requestCancellation([request.id])
        XCTAssertTrue(SketchLibrary(url: url).outbox.isEmpty)
        let control = CompanionControl(target: target, action: .stop, executionID: UUID())
        try await library.retainStop(control)
        let reopened = SketchLibrary(url: url)
        XCTAssertEqual(reopened.stopsReadyForTransport, [control])
        let retried = try await reopened.retainStop(.init(target: target, action: .stop, executionID: control.executionID))
        XCTAssertEqual(retried, control, "retry preserves the original control identity")
        try await reopened.resolveStop(control.id)
        XCTAssertTrue(SketchLibrary(url: url).pendingStops.isEmpty)
    }

    func testBindingReceiptMustMatchLatestSelectionAndCannotCrossSessionSwitch() throws {
        let library = SketchLibrary(url: try storeURL())
        let session = CompanionSession(library: library)
        session.link = .connected(host: "fixture", workspace: nil)
        let host = CompanionSession.Host(name: "fixture", endpoint: .hostPort(host: "127.0.0.1", port: 9))
        session.projects = ProjectList(projects: [], selectedID: "/a")
        let notebookID = library.selectedID
        let original = try XCTUnwrap(session.openWorkItem(nil, notebookID: notebookID))
        let superseding = try XCTUnwrap(session.openWorkItem(nil, notebookID: notebookID))
        let target = CompanionTarget(projectID: "/a", conversation: .draft(UUID()))
        session.receive(.taskBound(.init(notebookID: notebookID, target: target, title: "old", anchors: [], requestID: original.id)), host: host)
        XCTAssertNil(library.selected.target, "superseded receipt cannot bind authored ink")
        session.receive(.taskBound(.init(notebookID: notebookID, target: target, title: "current", anchors: [], requestID: superseding.id)), host: host)
        XCTAssertEqual(library.selected.target, target, "a matching receipt calibrates the real receive path")
        let stale = try XCTUnwrap(session.openWorkItem(nil, notebookID: notebookID))
        let other = CompanionTarget(projectID: "/a", conversation: .session("other"))
        session.selectSession(other)
        session.receive(.taskBound(.init(notebookID: notebookID, target: target, title: "late", anchors: [], requestID: stale.id)), host: host)
        XCTAssertEqual(session.followedTarget, other)
        XCTAssertEqual(library.selected.target, target)
        session.startBrowsing()
    }

    func testAfterTurnTextUsesDurablePromptIntakeAndRetainsItsOriginalTask() async throws {
        let url = try storeURL()
        let library = SketchLibrary(url: url)
        let session = CompanionSession(library: library)
        let target = CompanionTarget(projectID: "/a", conversation: .session("running"))
        session.projects = ProjectList(projects: [], selectedID: "/a")
        session.selectSession(target)
        session.transcript = TranscriptSnapshot(projectID: "/a", conversationTitle: "Running", isRunning: true, entries: [], target: target, executionID: UUID())
        XCTAssertTrue(session.sendText("Do the follow-up after this turn", afterCurrentTurn: true))
        for _ in 0..<50 {
            if library.outbox.count == 1 && session.queuedSubmissions.count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.outbox.count, 1, "the real intake must persist the follow-up")
        XCTAssertEqual(session.queuedSubmissions.count, 1)
        XCTAssertEqual(library.outbox.first?.submission.note, "Do the follow-up after this turn")
        XCTAssertNil(library.outbox.first?.submission.workIntent, "a plain prompt waits for a new turn instead of becoming an audit-only injected queue entry")
        session.selectSession(.init(projectID: "/a", conversation: .session("other")))
        try await library.flush()
        let reopened = SketchLibrary(url: url)
        XCTAssertEqual(reopened.outbox.first?.submission.target, target)
        XCTAssertEqual(reopened.outbox.first?.transmissionAttempted, false)
    }

    func testExplicitReplacementGoalPersistsAsRetargetInsteadOfOrdinarySteer() async throws {
        let library = SketchLibrary(url: try storeURL())
        let session = CompanionSession(library: library)
        let target = CompanionTarget(projectID: "/a", conversation: .session("running"))
        session.projects = ProjectList(projects: [], selectedID: "/a")
        session.selectSession(target)
        session.transcript = TranscriptSnapshot(projectID: "/a", conversationTitle: "Running", isRunning: true, entries: [], target: target, executionID: UUID())
        XCTAssertTrue(session.sendText("Replace the objective with a docs fix", replaceGoal: true))
        for _ in 0..<50 {
            if library.outbox.count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = try XCTUnwrap(library.outbox.first?.submission)
        XCTAssertEqual(request.workIntent?.mode, .retarget)
        XCTAssertEqual(request.target, target)
        XCTAssertEqual(request.note, "Replace the objective with a docs fix")
    }

    func testTextCorrectionPersistsBeforeClearingAndDeliveryUsesItsOwnTaskPhase() async throws {
        let library = SketchLibrary(url: try storeURL())
        let session = CompanionSession(library: library)
        let first = CompanionTarget(projectID: "/a", conversation: .session("first"))
        let second = CompanionTarget(projectID: "/a", conversation: .session("second"))
        let host = CompanionSession.Host(name: "fixture", endpoint: .hostPort(host: "127.0.0.1", port: 9))
        session.projects = ProjectList(projects: [], selectedID: "/a")
        session.selectSession(first)
        session.transcript = TranscriptSnapshot(projectID: "/a", conversationTitle: "First", isRunning: true, entries: [], target: first)
        var retained: Bool?
        XCTAssertTrue(session.sendText("Keep this correction", onRetained: { retained = $0 }))
        for _ in 0..<50 {
            if retained != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(retained, true)
        let correction = try XCTUnwrap(library.outbox.first?.submission)
        XCTAssertEqual(correction.workIntent?.mode, .correct)
        let followUp = Submission(id: UUID().uuidString, note: "Later", target: first, attachments: [])
        session.selectSession(second)
        session.transcript = TranscriptSnapshot(projectID: "/a", conversationTitle: "Second", isRunning: true, entries: [], target: second)
        session.receive(.sessions(.init(sessions: [.init(target: first, title: "First", isRunning: true), .init(target: second, title: "Second", isRunning: true)], selected: second)), host: host)
        XCTAssertFalse(session.canDispatch(followUp), "a running first task calibrates the after-turn hold")
        XCTAssertTrue(session.canDispatch(correction), "a correction remains deliverable while its own task runs")
        session.receive(.sessions(.init(sessions: [.init(target: first, title: "First", isRunning: false), .init(target: second, title: "Second", isRunning: true)], selected: second)), host: host)
        XCTAssertTrue(session.canDispatch(followUp), "the second task's running state cannot block the first task's new prompt")
        XCTAssertEqual(library.outbox.first?.submission.target, first)
    }

    func testUnavailableNotebookStorageCannotClaimTextRetention() {
        let session = CompanionSession()
        session.projects = ProjectList(projects: [], selectedID: "/a")
        session.selectSession(.init(projectID: "/a", conversation: .session("first")))
        var retained: Bool?
        XCTAssertTrue(session.sendText("Keep this unsaved draft", onRetained: { retained = $0 }))
        XCTAssertEqual(retained, false)
        XCTAssertTrue(session.queuedSubmissions.isEmpty)
        XCTAssertNotNil(session.notice)
    }
}
