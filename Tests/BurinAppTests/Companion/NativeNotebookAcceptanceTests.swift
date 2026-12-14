import Foundation
import AppKit
import BurinCompanionKit
@testable import BurinCore
import XCTest
import AcceptanceSupport
@testable import BurinApp

/// The real native turn runner, host tools, and canonical journal. Only the
/// model response is deterministic; no admission receipt or effect is mocked.
@MainActor
final class NativeNotebookAcceptanceTests: XCTestCase {
    private static let codingVerifier = "swift test --package-path apps/ipad/BurinCompanionKit"
    private static let codingTask = """
    Improve VoiceOver for Burin Draw's DiagramView. It currently reads counts and omits the diagram's actual labels and relationships.
    Before editing, use ask_user to ask whether to include just labels or labels and directed connections, with exactly these options in this order: Labels only; Labels and directed connections. Honor that answer. Do not delegate.
    Add a pure public accessibilityDescription property to RecognizedDiagram in BurinCompanionKit and serve it from DiagramView's accessibility value. Preserve the existing count summary and visible controls.
    If labels only is chosen, include actual label text but no relationship sentences. If directed connections is chosen, include actual labels and sentences in the form "SOURCE points to DESTINATION." honoring arrowheads, including arrows at the start and at both ends. Do not invent a direction for a plain line or a binding for an unattached endpoint.
    Use the latest submitted drawing, including any correction while the question is pending, as the primary example in a meaningful package regression. Keep the original drawing intact. Run exactly `swift test --package-path apps/ipad/BurinCompanionKit` to check the package. Leave the patch uncommitted so I can review and integrate it.
    """

    /// Opt-in qualification of a live coding turn. Run each choice in a fresh
    /// isolated checkout, then compare the actual patch and package test output.
    func testLiveInkChoiceAndCorrectionDriveARepositoryChange() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["BURIN_DRAW_CODING_PROBE_PROJECT"],
              let model = env["BURIN_DRAW_PROBE_MODEL"],
              let choice = env["BURIN_DRAW_CODING_PROBE_CHOICE"].flatMap(Int.init),
              (0...1).contains(choice) else {
            throw XCTSkip("Live coding qualification requires an isolated project, catalog model, and choice.")
        }
        let project = URL(fileURLWithPath: root).resolvingSymlinksInPath()
        try NotebookProbe.prepareHostedInference(project: project)
        let view = project.appendingPathComponent("apps/ipad/BurinCompanion/DiagramView.swift")
        let before = try Data(contentsOf: view)
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        let approvals = handleLiveCompilerApprovals(manager, project: project)
        defer { approvals.cancel() }
        TestbenchRunSettingsStore.shared.configure(projectRoot: project.path)
        TestbenchRunSettingsStore.shared.setMode(.live)
        try await NotebookProbe.selectOpenAIModel(model, for: manager)
        let route = await HarnLLMEnvironment.resolve(providerName: "openai", modelName: model, projectRoot: project.path)
        guard route.route.supply != .unavailable else { return XCTFail(route.route.explanation) }
        let regionID = UUID()
        let options = ["Labels only", "Labels and directed connections"]
        func submission(_ png: Data, revision: UInt64, mode: WorkIntent.Mode, note: String) -> Submission {
            Submission(id: UUID().uuidString, note: note, target: manager.companionTarget, attachments: [.sketch(.init(pages: [.init(index: 0, width: 800, height: 520, png: png, strokes: [], recognizedText: [])])), .workIntent(.init(regionID: regionID, revision: revision, mode: mode))])
        }
        let task = Self.codingTask
        try await declareCodingGoal(manager, project: project, task: task)
        let originalPNG = try NotebookProbe.arrowImage(reversed: false)
        let original = submission(originalPNG, revision: 1, mode: .execute, note: task)
        let started = Date()
        let admitted = await (try CompanionSubmissionRequest(original)).admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { _ in }).value
        guard admitted == .started else { return XCTFail("Notebook admission failed: \(admitted)") }
        try await waitUntil("the live material choice", timeout: 300) {
            manager.pendingPlannerQuestion != nil || (!manager.admittingTurn && !manager.isProcessing)
        }
        let question = try XCTUnwrap(manager.pendingPlannerQuestion, "admitting=\(manager.admittingTurn), running=\(manager.isProcessing)\n" + manager.entries.suffix(3).map(\.text).joined(separator: "\n"))
        XCTAssertEqual(question.request.options, options)
        XCTAssertEqual(try Data(contentsOf: view), before, "execution must wait for the answer")
        let correction = submission(try NotebookProbe.arrowImage(reversed: true), revision: 2, mode: .correct, note: "The arrow is corrected in this latest drawing. Preserve the exact labels and read its direction from the arrowhead. Use this corrected sample for the chosen accessibility regression.")
        let reply = try await CompanionNotebookService.draw(submission: correction, conversation: manager)
        try reply.drawing.validate()
        let labels = reply.drawing.diagram.labels
        let source = try XCTUnwrap(labels.first { $0.text.lowercased() == "saved turn" }?.shapeID)
        let destination = try XCTUnwrap(labels.first { $0.text.lowercased() == "original ink" }?.shapeID)
        XCTAssertTrue(NotebookProbe.hasSingleDirectedEdge(reply.drawing.diagram, from: source, to: destination), "the model-produced reply must reflect the corrected geometry")
        var correctionAccepted: Bool?
        let corrected = await (try CompanionSubmissionRequest(correction)).admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { correctionAccepted = $0 }).value
        XCTAssertEqual(corrected, .started)
        let boxes = [Rect(x: 20, y: 20, width: 240, height: 36), Rect(x: 20, y: 72, width: 240, height: 36)]
        let y = boxes[choice].y
        let ink = [InkStroke(id: "choice-tick", points: [.init(x: 28, y: y + 13), .init(x: 37, y: y + 24), .init(x: 55, y: y + 6)])]
        let selected = QuestionInk.selection(strokes: ink, boxes: boxes, multiple: question.request.multiple)
        XCTAssertFalse(selected.ambiguous)
        XCTAssertEqual(selected.selected, [choice])
        manager.submitPlannerAnswer(entryID: question.id, answer: options[choice])
        try await waitUntil("the live coding turn's terminal state", timeout: 900) {
            !manager.admittingTurn && !manager.isProcessing && manager.activeVMBridge?.isPromptRequestPending != true
        }
        XCTAssertEqual(correctionAccepted, true)
        XCTAssertNotEqual(try Data(contentsOf: view), before, "the selected answer must lead to a real repository edit")
        try await assertCanonicalAnswer(manager, project: project, answer: options[choice])
        let saved = try HarnCanonicalSessionStore(projectRoot: project).userMessages(callerID: original.id)
        XCTAssertEqual(saved.count, 1)
        let restored = try XCTUnwrap(CompanionNotebookService.submission(from: saved[0].content, target: manager.companionTarget, id: original.id))
        XCTAssertEqual(restored.images, [originalPNG])
        try writeCodingEvidence(project: project, reply: reply, original: original, correction: correction)
        try await recordLiveUsage(manager, project: project, choice: options[choice], started: started, visualCost: reply.costUSD)
        FileHandle.standardError.write(Data("Live drawing coding qualification: choice=\(options[choice]), project=\(project.path), visualCostUSD=\(reply.costUSD.map { String($0) } ?? "unknown")\n".utf8))
    }

    private func declareCodingGoal(_ manager: ConversationManager, project: URL, task: String) async throws {
        let result = try await LightweightPipelineRunner(projectRoot: project.path).run(
            pipeline: "session/goal",
            input: .dict([
                "session_goal_id": .string(manager.sessionGoalIdentifier()),
                "args": .list([.string("set"), .string(task), .string("--verify"), .string(Self.codingVerifier)]),
                "output_format": .string("json")
            ]), timeout: 20)
        let data = try XCTUnwrap(result?.data(using: .utf8))
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(response["ok"] as? Bool, true)
        try await requireDeclaredCodingVerifier(manager)
    }

    private func requireDeclaredCodingVerifier(_ manager: ConversationManager) async throws {
        let goal = try await sessionGoal(manager)
        guard goal["verify_command"] as? String == Self.codingVerifier,
              goal["verify_command_source"] as? String == "user" else {
            throw NSError(domain: "NativeNotebookAcceptance", code: 3, userInfo: [NSLocalizedDescriptionKey: "The task did not retain its explicitly declared package verifier."])
        }
    }

    private func handleLiveCompilerApprovals(_ manager: ConversationManager, project: URL) -> Task<Void, Never> {
        let queue = manager.approvalQueue
        return Task {
            for await pending in await queue.subscribe() {
                guard !Task.isCancelled else { return }
                for item in pending {
                    let command = item.request.rawArguments["command"]?.stringValue ?? ""
                    let approved = authorizedSwiftParse(command, project: project) || command == "swift test --package-path apps/ipad/BurinCompanionKit" || command == "swift test --package-path apps/ipad/BurinCompanionKit 2>&1"
                    if !approved { XCTFail("The live probe needs an unanticipated \(item.request.toolName) permission; no permission was granted.") }
                    await queue.resolve(id: item.id, decision: AgentToolApprovalDecision(approved: approved, reason: "Scoped native coding qualification compiler decision"), scope: .session)
                    if !approved { manager.cancelCurrentOperation(); return }
                }
            }
        }
    }

    private func authorizedSwiftParse(_ command: String, project: URL) -> Bool {
        let resolvedRoot = project.resolvingSymlinksInPath().path
        let roots = ["apps/ipad/BurinCompanionKit/Sources", "apps/ipad/BurinCompanionKit/Tests", "apps/ipad/BurinCompanion"]
        var candidates: [URL] = []
        for root in roots {
            guard let files = FileManager.default.enumerator(at: project.appendingPathComponent(root), includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { continue }
            for case let file as URL in files where file.pathExtension == "swift" {
                candidates.append(file)
            }
        }
        let scratch = (try? FileManager.default.contentsOfDirectory(at: project.appendingPathComponent(".harn-tmp"), includingPropertiesForKeys: nil)) ?? []
        candidates += scratch.filter { $0.lastPathComponent.hasPrefix("burin-authoritative-preedit") }.map { $0.appendingPathComponent("preedit.swift") }
        return candidates.contains { file in
            guard file.resolvingSymlinksInPath().path.hasPrefix(resolvedRoot + "/"), FileManager.default.fileExists(atPath: file.path) else { return false }
            return [file.path, file.resolvingSymlinksInPath().path].contains { path in
                let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
                return command == "swiftc -parse \(quoted) 2>&1"
            }
        }
    }

    func testLiveCompilerPermissionScopeRejectsOtherCommandsAndExternalFiles() throws {
        let project = try makeProject()
        let source = project.appendingPathComponent("apps/ipad/BurinCompanionKit/Sources/Example.swift")
        let snapshot = project.appendingPathComponent(".harn-tmp/burin-authoritative-preedit-control/preedit.swift")
        for file in [source, snapshot] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "struct Example {}".write(to: file, atomically: true, encoding: .utf8)
            let command = "swiftc -parse '\(file.path)' 2>&1"
            XCTAssertTrue(authorizedSwiftParse(command, project: project))
            XCTAssertFalse(authorizedSwiftParse(command + " && echo unapproved", project: project))
            XCTAssertFalse(authorizedSwiftParse(command.replacingOccurrences(of: "-parse", with: "-typecheck"), project: project))
        }
        let external = try makeProject().appendingPathComponent("External.swift")
        try "struct External {}".write(to: external, atomically: true, encoding: .utf8)
        XCTAssertFalse(authorizedSwiftParse("swiftc -parse '\(external.path)' 2>&1", project: project))
        let link = source.deletingLastPathComponent().appendingPathComponent("Linked.swift")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        XCTAssertFalse(authorizedSwiftParse("swiftc -parse '\(link.path)' 2>&1", project: project))
    }

    private func writeCodingEvidence(project: URL, reply: CompanionIllustration, original: Submission, correction: Submission) throws {
        let evidence = project.appendingPathComponent(".burin/draw-qualification")
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        try JSONEncoder().encode(reply).write(to: evidence.appendingPathComponent("corrected-visual-reply.json"))
        try JSONEncoder().encode(original).write(to: evidence.appendingPathComponent("original-submission.json"))
        try JSONEncoder().encode(correction).write(to: evidence.appendingPathComponent("correction-submission.json"))
    }

    private struct MeteredCodingCall: Decodable {
        let inputTokens: Int
        let outputTokens: Int
        let costUsd: Double?
        let accountingStatus: String
        let model: String
    }

    private func meteredCodingCalls(project: URL, sessionID: String) async throws -> [MeteredCodingCall] {
        let client = try await CompanionWorkspaces.canonicalClient(projectRoot: project.path)
        let timeline = try await client.fetchCanonicalSessionTimeline(sessionID: sessionID, limit: 4096)
        XCTAssertFalse(timeline.coverage.truncated)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try timeline.nodes.compactMap { node -> MeteredCodingCall? in
            guard let event = node.attributes.objectValue?["transcript_event"]?.objectValue,
                  event["kind"]?.stringValue == "llm_call", let metadata = event["metadata"] else { return nil }
            return try decoder.decode(MeteredCodingCall.self, from: JSONEncoder().encode(metadata))
        }
    }

    func testRecordedLiveUsageUsesCanonicalCallMeter() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["BURIN_DRAW_METER_PROJECT"], let sessionID = env["BURIN_DRAW_METER_SESSION"] else {
            throw XCTSkip("Meter replay requires a recorded live project and session.")
        }
        let calls = try await meteredCodingCalls(project: URL(fileURLWithPath: root), sessionID: sessionID)
        XCTAssertFalse(calls.isEmpty)
        XCTAssertGreaterThan(calls.reduce(0) { $0 + $1.inputTokens + $1.outputTokens }, 0)
        XCTAssertEqual(calls.compactMap(\.costUsd).count, calls.count)
        XCTAssertTrue(calls.allSatisfy { $0.accountingStatus == "reported" })
        FileHandle.standardError.write(Data("Canonical coding meter: calls=\(calls.count), inputTokens=\(calls.reduce(0) { $0 + $1.inputTokens }), outputTokens=\(calls.reduce(0) { $0 + $1.outputTokens }), costUSD=\(calls.compactMap(\.costUsd).reduce(0, +))\n".utf8))
    }

    private func recordLiveUsage(_ manager: ConversationManager, project: URL, choice: String, started: Date, visualCost: Double?) async throws {
        try await requireDeclaredCodingVerifier(manager)
        guard case .session(let sessionID) = manager.companionTarget.conversation else {
            return XCTFail("the coding run must have a canonical session identity")
        }
        let client = try await CompanionWorkspaces.canonicalClient(projectRoot: project.path)
        let calls = try await meteredCodingCalls(project: project, sessionID: sessionID)
        XCTAssertFalse(calls.isEmpty, "the live model must have actual metering events")
        let inputTokens = calls.reduce(0) { $0 + $1.inputTokens }
        let outputTokens = calls.reduce(0) { $0 + $1.outputTokens }
        XCTAssertGreaterThan(inputTokens + outputTokens, 0)
        let costs = calls.compactMap(\.costUsd)
        let recap = try await client.fetchCanonicalSessionRecap(sessionID: sessionID)
        let terminal = recap.snapshot?.turns.last?.terminal
        XCTAssertEqual(terminal?.state, .complete, "an interrupted check cannot qualify as a completed coding turn")
        XCTAssertEqual(terminal?.kind, "natural")
        XCTAssertEqual(terminal?.finalStatus, "done")
        let usage: [String: Any] = [
            "sessionID": sessionID,
            "models": Array(Set(calls.map(\.model))).sorted(),
            "meterSource": "canonical_llm_call_events",
            "meteredCalls": calls.count,
            "callsWithCost": costs.count,
            "accountingStatuses": Array(Set(calls.map(\.accountingStatus))).sorted(),
            "terminalKind": terminal?.kind ?? "unreported",
            "terminalStatus": terminal?.finalStatus ?? "unreported",
            "choice": choice,
            "wallSeconds": Date().timeIntervalSince(started),
            "inputTokens": inputTokens,
            "outputTokens": outputTokens,
            "codingCostUSDObserved": costs.isEmpty ? NSNull() : costs.reduce(0, +) as Any,
            "visualCostUSD": visualCost.map { $0 as Any } ?? NSNull()
        ]
        try JSONSerialization.data(withJSONObject: usage, options: [.prettyPrinted, .sortedKeys]).write(to: project.appendingPathComponent(".burin/draw-qualification/usage.json"))
    }

}

extension NativeNotebookAcceptanceTests {
    func testExplicitPlanApprovalStartsAnEditingTurn() async throws {
        let project = try makeProject()
        // A leaked parent policy must make the real runtime fail to start.
        let inheritedSandbox = getenv("BURIN_SANDBOX_CONFIG").map { String(cString: $0) }
        let missingSandbox = project.appendingPathComponent("missing-sandbox.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingSandbox.path))
        guard setenv("BURIN_SANDBOX_CONFIG", missingSandbox.path, 1) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        addTeardownBlock {
            if let inheritedSandbox {
                setenv("BURIN_SANDBOX_CONFIG", inheritedSandbox, 1)
            } else {
                unsetenv("BURIN_SANDBOX_CONFIG")
            }
        }
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        let plan: [String: Any] = [
            "mode": "fast_execute", "direction": "Write the notes file",
            "targets": ["notes.txt"], "tasks": ["Write notes.txt"],
            "verification": ["pnpm test"], "ready": true
        ]
        let rows: [[String: Any]] = [
            ["schemaVersion": 1, "strictScopes": false],
            ["id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "ok"],
            ["id": "plan", "scope": "agent.main", "consume": "once", "match": "*", "text": "Proposing the edit.",
             "tool_calls": [["name": "emit_plan", "arguments": ["plan": plan]]]],
            ["id": "done", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "Plan ready.\n\n##DONE##"]
        ]
        let lines = try rows.map { try XCTUnwrap(String(bytes: JSONSerialization.data(withJSONObject: $0), encoding: .utf8)) }
        let fixture = project.appendingPathComponent("native-explicit-plan.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: fixture, atomically: true, encoding: .utf8)
        TestbenchRunSettingsStore.shared.configure(projectRoot: project.path)
        TestbenchRunSettingsStore.shared.setMockFixturePath(fixture.path)
        TestbenchRunSettingsStore.shared.setMode(.mock)

        manager.setAssistantAccess(.plan)
        XCTAssertTrue(manager.startTurn("Write notes.txt", images: [], contentBlocks: []))
        try await waitUntil("the explicit planning turn") { !manager.admittingTurn && !manager.isProcessing }
        XCTAssertEqual(manager.acceptedAssistantTurn?.authority, .plan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("notes.txt").path))
        let caller = try XCTUnwrap(manager.entries.first { $0.kind == .userMessage })
        let authored = try HarnCanonicalSessionStore(projectRoot: project).userMessages(callerID: caller.id.uuidString)
        let session = try XCTUnwrap(authored.first).sessionID
        let client = try await CompanionWorkspaces.canonicalClient(projectRoot: project.path)
        var exchanges: [HarnSessionRecapToolExchange] = []
        try await waitUntil("the canonical plan result", timeout: 10) {
            let recap = try await client.fetchCanonicalSessionRecap(sessionID: session)
            exchanges = recap.snapshot?.turns.flatMap(\.iterations).flatMap(\.tools).filter { $0.toolName == "emit_plan" } ?? []
            return exchanges.contains { $0.resultObserved }
        }
        let diagnostic = try XCTUnwrap(String(bytes: JSONEncoder().encode(exchanges), encoding: .utf8))
        XCTAssertEqual(exchanges.count, 1, diagnostic)
        XCTAssertEqual(exchanges.first?.state, .completed, diagnostic)
        let proposed = try XCTUnwrap(manager.entries.last { $0.kind == .plannerPlan }, diagnostic)

        try configureApprovedFixture(project: project, manager: manager, output: "approved", question: false)
        manager.pendingPlanApproval = false
        manager.approvePlannerPlan(entryID: proposed.id)
        XCTAssertEqual(manager.acceptedAssistantTurn?.authority, .write)
        try await waitUntil("the approved editing turn") { !manager.admittingTurn && !manager.isProcessing }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("notes.txt"), encoding: .utf8), "approved")
    }

    func testWithdrawalBeforeQueuedAdmissionStartsPreventsTheTurn() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        try configureApprovedFixture(project: project, manager: manager, output: "must-not-run", question: true)
        let workspaces = CompanionWorkspaces()
        workspaces.register(manager)
        let reader = try await CompanionWorkspaces.canonicalClient(projectRoot: project.path)
        _ = try await reader.listSessions(limit: 1)
        let request = try CompanionSubmissionRequest(.init(id: UUID().uuidString, note: "Withdraw before queued work starts", target: manager.companionTarget, attachments: []))
        let admission = request.admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { _ in })
        let withdrawal = request.withdraw(in: workspaces)
        let result = await admission.value
        let receipt = await withdrawal.value
        guard case .refused = result else { return XCTFail("queued admission started after withdrawal: \(result)") }
        XCTAssertEqual(receipt.status, .notAdmitted)
        XCTAssertTrue(manager.entries.isEmpty)
    }

    func testWithdrawalDuringJournalReconciliationFencesOnlyItsOwnAdmission() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        let workspaces = CompanionWorkspaces()
        workspaces.register(manager)
        let reader = try await CompanionWorkspaces.canonicalClient(projectRoot: project.path)
        _ = try await reader.listSessions(limit: 1)
        let request = try CompanionSubmissionRequest(.init(id: UUID().uuidString, note: "Withdraw before admission", target: manager.companionTarget, attachments: []))
        let generation = manager.executionGeneration
        var withdrawal: Task<WithdrawalReceipt, Never>?
        let admission = await request.admit(to: manager, ownerIsCurrent: {
            withdrawal = request.withdraw(in: workspaces)
            return true
        }, onCanonicalAcceptance: { _ in XCTFail("withdrawn input must never be authored") }).value
        guard case .refused = admission else { return XCTFail("withdrawn admission started: \(admission)") }
        let receipt = await (try XCTUnwrap(withdrawal)).value
        XCTAssertEqual(receipt.status, .notAdmitted)
        XCTAssertEqual(manager.executionGeneration, generation)
        XCTAssertTrue(manager.entries.isEmpty)
        XCTAssertTrue(manager.pendingCompanionAdmissions.isEmpty)
    }

    func testWithdrawingAnUnknownRequestDoesNotCancelAnIdleOwner() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        let workspaces = CompanionWorkspaces()
        workspaces.register(manager)
        let reader = try await CompanionWorkspaces.canonicalClient(projectRoot: project.path)
        _ = try await reader.listSessions(limit: 1)
        let request = try CompanionSubmissionRequest(.init(id: UUID().uuidString, note: "An unsent drawing", target: manager.companionTarget, attachments: []))
        let generation = manager.executionGeneration
        let entries = manager.entries.count
        let receipt = await request.withdraw(in: workspaces).value
        XCTAssertEqual(receipt.status, .notAdmitted)
        XCTAssertEqual(manager.executionGeneration, generation, "an unrelated withdrawal cannot invalidate the owner's work")
        XCTAssertEqual(manager.entries.count, entries)
    }

    func testOriginalDrawingQuestionReconnectAndFollowUpReachCanonicalExecution() async throws {
        let project = try makeProject()
        await NotebookProbe.preserveModelSelection(in: self)
        let registry = ModelRegistry.shared
        let ambient = try XCTUnwrap(registry.model(id: "devstral-small-2:24b", provider: .ollama))
        XCTAssertTrue(registry.selectModel(ambient))
        await registry.waitForSelection()
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        try configureApprovedFixture(project: project, manager: manager, output: "first", question: true)
        let image = NSImage(size: NSSize(width: 20, height: 20))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 20, height: 20).fill()
        image.unlockFocus()
        let png = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
        let submission = Submission(id: UUID().uuidString, note: "Keep this original drawing and ask before the edit", target: manager.companionTarget, attachments: [.sketch(.init(pages: [.init(index: 0, width: 20, height: 20, png: png, strokes: [], recognizedText: [])])), .workIntent(.init(regionID: UUID(), revision: 1, mode: .execute))])
        let request = try CompanionSubmissionRequest(submission)
        var accepted: Bool?
        let admission = await request.admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { accepted = $0 }).value
        guard admission == .started else { return XCTFail("Notebook admission failed: \(admission)") }
        try await waitUntil("a genuine runtime question") { manager.pendingPlannerQuestion != nil || (!manager.admittingTurn && !manager.isProcessing) }
        let question = try XCTUnwrap(manager.pendingPlannerQuestion, manager.entries.suffix(3).map(\.text).joined(separator: "\n"))
        XCTAssertEqual(manager.provider?.modelId, "gpt-6-luna")
        XCTAssertEqual(manager.provider?.harnProviderName, "openai")
        XCTAssertEqual(question.request.options, ["Proceed", "Stop"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("notes.txt").path), "the real question must block the pending mutation")
        let followUpID = UUID()
        XCTAssertFalse(manager.startTurn("After this turn", images: [], contentBlocks: [], messageID: followUpID), "the host intake must retain the follow-up while the current turn is outstanding")
        manager.submitPlannerAnswer(entryID: UUID(), answer: "Stop")
        XCTAssertEqual(manager.pendingPlannerQuestion?.id, question.id, "a stale answer must not release the question")
        manager.submitPlannerAnswer(entryID: question.id, answer: "Proceed")
        try await waitUntil("the first turn's terminal state") { !manager.admittingTurn && !manager.isProcessing }
        XCTAssertEqual(accepted, true, "only the real journal acknowledgement grants acceptance")
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("notes.txt"), encoding: .utf8), "first")
        try await assertCanonicalAnswer(manager, project: project)
        let recovered = try await request.savedTarget()
        let target = try XCTUnwrap(recovered)
        XCTAssertEqual(target, manager.companionTarget)
        let retried = await request.admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { _ in XCTFail("reconciliation must not dispatch another prompt") }).value
        XCTAssertEqual(retried, .saved(target), "disconnect after admission must reconcile instead of dispatching another turn")
        var conflict = submission
        conflict.note = "different immutable bytes"
        let conflicted = await (try CompanionSubmissionRequest(conflict)).admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { _ in XCTFail("conflicting input must not dispatch") }).value
        guard case .refused = conflicted else { return XCTFail("the same identity with different bytes must fail") }
        let store = HarnCanonicalSessionStore(projectRoot: project)
        let authored = try store.userMessages(callerID: submission.id)
        XCTAssertEqual(authored.count, 1, "a measured nonempty canonical census must contain exactly one admission")
        let restored = try XCTUnwrap(CompanionNotebookService.submission(from: authored[0].content, target: target, id: submission.id))
        XCTAssertEqual(restored.images, [png])
        XCTAssertEqual(restored.attachments, submission.attachments)
        XCTAssertTrue(manager.entries.contains { $0.kind == .plannerQuestion && $0.toolResult == "Proceed" }, "the genuine answer must return to the blocked tool")

        try configureApprovedFixture(project: project, manager: manager, output: "follow-up", question: false)
        XCTAssertTrue(manager.startTurn("After this turn", images: [], contentBlocks: [], messageID: followUpID))
        try await waitUntil("the follow-up's terminal state") { !manager.admittingTurn && !manager.isProcessing }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("notes.txt"), encoding: .utf8), "follow-up", "the next prompt must execute a real tool, not an audit-only queue receipt")
        XCTAssertEqual(try store.userMessages(callerID: followUpID.uuidString).count, 1)
        XCTAssertEqual(try store.userMessages(callerID: submission.id).first?.content, authored[0].content, "later turns must not rewrite the original attachment")
    }

    func testNotebookMilestoneDoesNotRetireAWaitingQuestion() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        try configureApprovedFixture(project: project, manager: manager, output: "answered-after-wait", question: true)
        let submission = Submission(id: UUID().uuidString, note: "Ask before the edit", target: manager.companionTarget, attachments: [.workIntent(.init(regionID: UUID(), revision: 1, mode: .execute))])
        let admitted = await (try CompanionSubmissionRequest(submission)).admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { _ in }).value
        XCTAssertEqual(admitted, .started)
        try await waitUntil("the blocking notebook question") { manager.pendingPlannerQuestion != nil }
        let question = try XCTUnwrap(manager.pendingPlannerQuestion)
        let bridge = try XCTUnwrap(manager.activeVMBridge)
        let milestone = try XCTUnwrap(manager.notebookMilestoneTask, "the question must start its automatic recap")
        let recap = await milestone.value
        let snapshot = try XCTUnwrap(recap, "the automatic recap must complete with a canonical snapshot")
        XCTAssertTrue(snapshot.turns.flatMap(\.iterations).flatMap(\.tools).contains { $0.toolName == "ask_user" && $0.callObserved })
        XCTAssertEqual(manager.pendingPlannerQuestion?.id, question.id)
        XCTAssertTrue(manager.isProcessing, manager.entries.suffix(2).map(\.text).joined(separator: "\n"))
        XCTAssertTrue(manager.activeVMBridge === bridge && bridge.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("notes.txt").path))
        manager.submitPlannerAnswer(entryID: question.id, answer: "Proceed")
        try await waitUntil("the answered notebook turn") { !manager.admittingTurn && !manager.isProcessing && manager.activeVMBridge?.isPromptRequestPending != true }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("notes.txt"), encoding: .utf8), "answered-after-wait")
    }

    func testDecliningOptionalSwiftChecksDoesNotLoseTheAppliedEdit() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let relative = "apps/ipad/BurinCompanionKit/Sources/BurinCompanionKit/InkRecognizer.swift"
        let target = project.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source.appendingPathComponent(relative), to: target)
        try FileManager.default.copyItem(at: source.appendingPathComponent("apps/ipad/BurinCompanionKit/Package.swift"), to: project.appendingPathComponent("apps/ipad/BurinCompanionKit/Package.swift"))
        try "present".write(to: project.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        // Writing the check report deliberately reaches command consent; an in-workspace parse is read-only.
        let verificationCommand = "swift test --package-path apps/ipad/BurinCompanionKit > optional-swift-check.log"
        try configureApprovedFixture(project: project, manager: manager, output: "", question: true, editArguments: ["action": "insert_after", "path": relative, "anchor": "        self.unrecognizedStrokeIDs = unrecognizedStrokeIDs\n    }\n}", "content": "\n    public var accessibilityDescription: String { labels.map(\\.text).joined(separator: \", \") }", "reason": "Exercise the exact Swift edit boundary reached by the live notebook."], verificationCommand: verificationCommand)
        XCTAssertTrue(manager.startTurn("Ask, then edit the Swift diagram. The Swift package check is optional; if I decline it, keep the edit and report that the check did not run.", images: [], contentBlocks: []))
        try await waitUntil("the Swift edit boundary") { manager.pendingPlannerQuestion != nil }
        let bridge = try XCTUnwrap(manager.activeVMBridge)
        let queue = manager.approvalQueue
        var declined = 0
        var declinedCommands: [String] = []
        var declinedLabels: [[String]] = []
        let denials = Task {
            for await pending in await queue.subscribe() {
                guard !Task.isCancelled else { return }
                for item in pending {
                    let command = item.request.rawArguments["command"]?.stringValue ?? "no command"
                    let labels = item.request.policyDecision["risk_labels"]?.arrayValue?.compactMap(\.stringValue) ?? []
                    FileHandle.standardError.write(Data("Native edit declined permission: command=\(command), risk_labels=\(labels), decision=denied\n".utf8))
                    declined += 1
                    declinedCommands.append(command)
                    declinedLabels.append(labels)
                    await queue.resolve(id: item.id, decision: AgentToolApprovalDecision(approved: false, reason: "Decline optional checks in the native edit control."))
                }
            }
        }
        defer { denials.cancel() }
        let question = try XCTUnwrap(manager.pendingPlannerQuestion)
        manager.submitPlannerAnswer(entryID: question.id, answer: "Proceed")
        try await waitUntil("the native Swift edit result", timeout: 60) { !manager.admittingTurn && !manager.isProcessing && manager.activeVMBridge?.isPromptRequestPending != true }
        XCTAssertGreaterThan(declined, 0, "the real command policy must actually request permission")
        XCTAssertTrue(declinedCommands.contains(verificationCommand), "the optional Swift check must reach consent: \(declinedCommands)")
        XCTAssertTrue(zip(declinedCommands, declinedLabels).contains { $0.0 == verificationCommand && $0.1.contains("write_intent") }, "the actual check must carry the deliberate report-write risk")
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("optional-swift-check.log").path), "the declined command must not start")
        XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains("accessibilityDescription"))
        let client = try await CompanionWorkspaces.canonicalClient(projectRoot: project.path)
        let recap = try await client.fetchCanonicalSessionRecap(sessionID: XCTUnwrap(bridge.sessionId))
        let snapshot = try XCTUnwrap(recap.snapshot)
        XCTAssertTrue(snapshot.turns.flatMap(\.iterations).flatMap(\.tools).contains { $0.toolName == "edit" && $0.resultObserved })
        let check = try XCTUnwrap(snapshot.turns.flatMap(\.iterations).flatMap(\.tools).first { $0.toolName == "run" && $0.input?.objectValue?["command"]?.stringValue == verificationCommand })
        XCTAssertTrue(check.resultObserved, "the denied check must have a canonical tool result")
        let checkOutput = try XCTUnwrap(String(data: try JSONEncoder().encode(check.output), encoding: .utf8))
        XCTAssertTrue(checkOutput.contains("Decline optional checks"), "the canonical result must retain the actual denial")
    }

    func testStopAtRealQuestionPreventsPendingMutatingTools() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        try configureApprovedFixture(project: project, manager: manager, output: "must-not-execute", question: true)
        XCTAssertTrue(manager.startTurn("Ask before changing notes", images: [], contentBlocks: []))
        try await waitUntil("the stop boundary") { manager.pendingPlannerQuestion != nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("notes.txt").path))
        let executionID = manager.executionGeneration
        XCTAssertFalse(manager.cancelCurrentOperation(ifExecutionID: UUID()), "a stale stop cannot cancel the active task")
        XCTAssertTrue(manager.cancelCurrentOperation(ifExecutionID: executionID))
        try await waitUntil("the cancelled terminal state") { !manager.admittingTurn && !manager.isProcessing }
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("notes.txt").path), "the later real edit tool must never execute after accepted Stop")
    }

    /// bc#6514: a stopped turn is recorded as stopped, not finished, so the
    /// sessions pane shows no checkmark and no "agent finished" notification
    /// fires, and the warm runtime still answers the next prompt.
    func testStoppedTurnIsRecordedAsStoppedAndTheNextTurnRuns() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        try configureApprovedFixture(project: project, manager: manager, output: "must-not-execute", question: true)
        let before = Set(HarnSessionRegistry.shared.entries.map(\.id))
        XCTAssertTrue(manager.startTurn("Ask before changing notes", images: [], contentBlocks: []))
        try await waitUntil("the stop boundary") { manager.pendingPlannerQuestion != nil }
        let stoppedRun = try XCTUnwrap(HarnSessionRegistry.shared.entries.first { !before.contains($0.id) && $0.kind == .agentLoop })
        XCTAssertTrue(manager.cancelCurrentOperation(ifExecutionID: manager.executionGeneration))
        try await waitUntil("the stopped run's terminal state") {
            let state = HarnSessionRegistry.shared.entries.first { $0.id == stoppedRun.id }?.state
            return state == .stopped || state == .finished || state == .failed
        }
        XCTAssertEqual(HarnSessionRegistry.shared.entries.first { $0.id == stoppedRun.id }?.state, .stopped)

        try configureApprovedFixture(project: project, manager: manager, output: "after-stop", question: false)
        let beforeNext = Set(HarnSessionRegistry.shared.entries.map(\.id))
        XCTAssertTrue(manager.startTurn("Write the notes now", images: [], contentBlocks: []))
        try await waitUntil("the next turn's completion") { !manager.admittingTurn && !manager.isProcessing }
        let nextRun = try XCTUnwrap(HarnSessionRegistry.shared.entries.first { !beforeNext.contains($0.id) && $0.kind == .agentLoop })
        XCTAssertEqual(nextRun.state, .finished, "the warm runtime must answer the prompt after a Stop")
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("notes.txt"), encoding: .utf8), "after-stop")
    }

    /// Launch flow 5: Stop during a running command ends the turn within 2 s
    /// and kills the command, every time, on the warm native runtime.
    func testStopDuringARunningCommandEndsTheTurnWithinTwoSeconds() async throws {
        var samples: [StopLatencySample] = []
        var stage = "preparing"
        defer {
            do {
                try writeStopLatencyEvidence(samples, stage: stage)
            } catch {
                XCTFail("Stop latency evidence could not be retained: \(error)")
            }
        }
        let project = try makeProject()
        do {
            _ = try await Self.processRunning("unused", executable: project.appendingPathComponent("absent-pgrep"))
            XCTFail("an unavailable process probe must not report command absence")
        } catch {}
        let marker = "31.\(UInt64.random(in: 1...UInt64.max))"
        let manager = try await makeManager(project)
        let lifecycle = TurnLifecycleRecorder()
        var latencies: [Double] = []
        for _ in 0..<5 {
            stage = "starting_command"
            try configureRunningCommandFixture(project: project, manager: manager, command: "sleep \(marker)")
            let before = Set(HarnSessionRegistry.shared.entries.map(\.id))
            XCTAssertTrue(manager.startTurn("Run the project tests", images: [], contentBlocks: []))
            try await waitForRunningTestCommand(marker: marker, manager: manager, lifecycle: lifecycle)
            let run = try XCTUnwrap(HarnSessionRegistry.shared.entries.first { !before.contains($0.id) && $0.kind == .agentLoop })
            let bridge = try XCTUnwrap(manager.activeVMBridge)
            stage = "observing_stop"
            let clock = ContinuousClock()
            let started = clock.now
            let promptWasPending = bridge.isPromptRequestPending
            var promptClearedSeconds: Double? = promptWasPending ? nil : 0
            var runtimeAliveAtPromptClear: Bool? = promptWasPending ? nil : bridge.isRunning
            var stoppedSeconds: Double?
            var commandExitSeconds: Double?
            var largestProbeSeconds = 0.0
            var largestPollGapSeconds = 0.0
            var lastPoll = started
            var probeCount = 0
            XCTAssertTrue(manager.cancelCurrentOperation(ifExecutionID: manager.executionGeneration))
            // The turn has ended only when the runtime reports the run stopped and its command is gone,
            // not when the composer flips back to idle.
            try await waitUntil("the stopped run and its command to end", timeout: 10) {
                largestPollGapSeconds = max(largestPollGapSeconds, Self.seconds(lastPoll.duration(to: clock.now)))
                if promptClearedSeconds == nil, !bridge.isPromptRequestPending {
                    promptClearedSeconds = Self.seconds(started.duration(to: clock.now))
                    runtimeAliveAtPromptClear = bridge.isRunning
                }
                let state = HarnSessionRegistry.shared.entries.first { $0.id == run.id }?.state
                let stopped = state == .stopped || state == .finished || state == .failed
                if stopped && stoppedSeconds == nil { stoppedSeconds = Self.seconds(started.duration(to: clock.now)) }
                let probeStarted = clock.now
                let running = try await Self.processRunning("sleep \(marker)")
                probeCount += 1
                largestProbeSeconds = max(largestProbeSeconds, Self.seconds(probeStarted.duration(to: clock.now)))
                if !running && commandExitSeconds == nil { commandExitSeconds = Self.seconds(started.duration(to: clock.now)) }
                lastPoll = clock.now
                return stopped && !running
            }
            let elapsed = Self.seconds(started.duration(to: clock.now))
            latencies.append(elapsed)
            samples.append(StopLatencySample(
                promptWasPendingBeforeStop: promptWasPending,
                promptRequestClearedSeconds: promptClearedSeconds,
                runtimeAliveAtPromptClear: runtimeAliveAtPromptClear,
                stoppedStateSeconds: try XCTUnwrap(stoppedSeconds),
                commandExitSeconds: try XCTUnwrap(commandExitSeconds),
                observationSeconds: elapsed, largestProbeSeconds: largestProbeSeconds,
                largestPollGapSeconds: largestPollGapSeconds, probeCount: probeCount
            ))
            XCTAssertEqual(HarnSessionRegistry.shared.entries.first { $0.id == run.id }?.state, .stopped)
        }
        stage = "complete"
        let sorted = latencies.sorted()
        FileHandle.standardError.write(Data("STOP_LATENCY_SECONDS p50=\(sorted[2]) max=\(sorted[4]) all=\(latencies)\n".utf8))
        XCTAssertLessThan(sorted[4], 2.0, "every Stop must end the turn within 2 s: \(latencies)")
    }

    private func waitForRunningTestCommand(
        marker: String, manager: ConversationManager, lifecycle: TurnLifecycleRecorder? = nil
    ) async throws {
        do {
            try await waitUntil("the test command to start", timeout: 60) {
                if !ModelRegistry.shared.isLoadingCatalog, let error = ModelRegistry.shared.catalogSelectionError {
                    throw NSError(domain: "NativeStopModelCatalog", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
                }
                return try await Self.processRunning("sleep \(marker)")
            }
        } catch {
            let context = manager.entries.suffix(6).map(\.text).joined(separator: "\n")
            if let sessionID = manager.representedSessionID,
               let client = try? await CompanionWorkspaces.canonicalClient(projectRoot: manager.projectRoot),
               let recap = try? await client.fetchCanonicalSessionRecap(sessionID: sessionID),
               let snapshot = recap.snapshot {
                FileHandle.standardError.write(Data("Command startup tool exchanges: \(snapshot.turns.flatMap(\.iterations).flatMap(\.tools))\n".utf8))
            }
            XCTFail("command startup failed; native transcript: \(context.prefix(4000))\n"
                    + "turn lifecycle, newest last:\n\(lifecycle?.recent() ?? "not recorded")")
            throw error
        }
    }

    private func configureRunningCommandFixture(project: URL, manager: ConversationManager, command: String) throws {
        let rows: [[String: Any]] = [
            ["schemaVersion": 1, "strictScopes": false],
            ["id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "ok"],
            ["id": "verify", "scope": "agent.main", "consume": "once", "match": "*", "text": "Running the command.", "tool_calls": [["name": "run", "arguments": ["command": command]]]],
            ["id": "done", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "Completed.\n\n##DONE##"]
        ]
        let lines = try rows.map { try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), encoding: .utf8)) }
        let path = project.appendingPathComponent("native-notebook-fixture.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
        TestbenchRunSettingsStore.shared.configure(projectRoot: project.path)
        TestbenchRunSettingsStore.shared.setMockFixturePath(path.path)
        TestbenchRunSettingsStore.shared.setMode(.mock)
        manager.pendingPlanApproval = true
    }

    private nonisolated static func processRunning(
        _ commandLine: String, executable: URL = URL(fileURLWithPath: "/usr/bin/pgrep")
    ) async throws -> Bool {
        try await Task.detached {
            let result = try SubprocessDrain.capture(
                executable: executable.path,
                arguments: ["-f", "^\(NSRegularExpression.escapedPattern(for: commandLine))$"],
                currentDirectory: nil, environment: nil, timeout: 3
            ).get()
            guard result.terminationReason == .exit, result.exitCode == 0 || result.exitCode == 1 else {
                throw NSError(domain: "NativeStopProcessProbe", code: Int(result.exitCode))
            }
            return result.exitCode == 0
        }.value
    }

    private nonisolated static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private struct StopLatencySample: Encodable {
        let promptWasPendingBeforeStop: Bool
        let promptRequestClearedSeconds: Double?
        let runtimeAliveAtPromptClear: Bool?
        let stoppedStateSeconds: Double
        let commandExitSeconds: Double
        let observationSeconds: Double
        let largestProbeSeconds: Double
        let largestPollGapSeconds: Double
        let probeCount: Int
    }

    private func writeStopLatencyEvidence(_ samples: [StopLatencySample], stage: String) throws {
        struct Receipt: Encodable {
            let schema = "burin.native_stop_latency.v1"
            let expected = 5
            let observed: Int
            let pending: Int
            let failingNames: [String]
            let stage: String
            let runner: String?
            let sourceCommit: String?
            let samples: [StopLatencySample]
        }
        let env = ProcessInfo.processInfo.environment
        let receipt = Receipt(
            observed: samples.count, pending: 5 - samples.count,
            failingNames: samples.enumerated().compactMap { $0.element.observationSeconds >= 2 ? "stop-\($0.offset + 1)" : nil },
            stage: stage, runner: env["RUNNER_NAME"], sourceCommit: env["GITHUB_SHA"], samples: samples
        )
        let encoded = try JSONEncoder().encode(receipt)
        FileHandle.standardError.write(encoded + Data("\n".utf8))
        if let directory = env["BURIN_NATIVE_STOP_EVIDENCE_DIR"] {
            let root = URL(fileURLWithPath: directory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try encoded.write(to: root.appendingPathComponent("stop-\(UUID().uuidString).json"), options: .atomic)
        }
    }

    func testGoalReplacementRetiresTheKnownGoalAndSurvivesTheNextPrompt() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        try configureApprovedFixture(project: project, manager: manager, output: "first", question: true)
        try await seedOriginalGoal(manager, project: project)
        manager.refreshSessionGoalBanner()
        try await waitUntil("the known original goal") { manager.activeSessionGoal?.objective == "Original objective" }
        XCTAssertTrue(manager.startTurn("Original objective", images: [], contentBlocks: []))
        try await waitUntil("the goal replacement boundary") { manager.pendingPlannerQuestion != nil }
        let question = try XCTUnwrap(manager.pendingPlannerQuestion)
        let before = try await sessionGoal(manager)
        let originalItems = try XCTUnwrap(before["acceptance_items"] as? [[String: Any]])
        XCTAssertEqual(originalItems.first?["id"] as? String, "known-original", "the retirement check needs a real original requirement")
        let request = try CompanionSubmissionRequest(Submission(id: UUID().uuidString, note: "Replacement objective", target: manager.companionTarget, attachments: [.workIntent(.init(regionID: UUID(), revision: 1, mode: .retarget))]))
        var accepted: Bool?
        let admitted = await request.admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { accepted = $0 }).value
        XCTAssertEqual(admitted, .started)
        manager.submitPlannerAnswer(entryID: question.id, answer: "Proceed")
        try await waitUntil("the retargeted turn's completion") { !manager.admittingTurn && !manager.isProcessing }
        XCTAssertEqual(accepted, true)
        let after = try await sessionGoal(manager)
        XCTAssertEqual(after["objective"] as? String, "Replacement objective")
        XCTAssertNotEqual(after["verify_command"] as? String, "test -f original-obsolete.txt", "the original goal's verifier must retire with its requirements")
        let active = try XCTUnwrap(after["acceptance_items"] as? [[String: Any]])
        XCTAssertFalse(active.contains { $0["text"] as? String == "Preserve the original requirement" }, "the replaced requirement must no longer be active")
        guard case .session = manager.companionTarget.conversation else { return XCTFail("the replacement must belong to the canonical session") }
        try configureApprovedFixture(project: project, manager: manager, output: "follow-up", question: false)
        XCTAssertTrue(manager.startTurn("Continue the replacement objective", images: [], contentBlocks: []))
        try await waitUntil("the next prompt's completion") { !manager.admittingTurn && !manager.isProcessing }
        // A delivered redirect may expire at the next turn; the original must not return either way.
        let continued = try await storedSessionGoal(manager)
        XCTAssertNotEqual(continued?["objective"] as? String, "Original objective", "continuing the task must not resurrect the retired objective")
        XCTAssertNotEqual(continued?["verify_command"] as? String, "test -f original-obsolete.txt")
    }

    private func sessionGoal(_ manager: ConversationManager) async throws -> [String: Any] {
        let goal = try await storedSessionGoal(manager)
        return try XCTUnwrap(goal)
    }

    private func storedSessionGoal(_ manager: ConversationManager) async throws -> [String: Any]? {
        let response = try await LightweightPipelineRunner(projectRoot: manager.projectRoot).run(pipeline: "session/goal", input: .dict(["session_goal_id": .string(manager.sessionGoalIdentifier()), "args": .list([.string("show")]), "output_format": .string("json")]), timeout: 20)
        let data = try XCTUnwrap(response?.data(using: .utf8))
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return result["goal"] as? [String: Any]
    }

    private func seedOriginalGoal(_ manager: ConversationManager, project: URL) async throws {
        // Seed from inside a staged bundled package so the confined runtime can read
        // the library and its locked packages, as it does for every bundled pipeline.
        let bundledGoal = try XCTUnwrap(HarnVMBridge.resolvePipeline(named: "session/goal", projectRoot: project.path))
        let stage = try HarnVMBridge.stageBundledPipeline(at: bundledGoal)
        defer { stage.cleanup() }
        let pipelines = try XCTUnwrap(stage.packageRoot).appendingPathComponent("pipelines", isDirectory: true)
        let library = pipelines.appendingPathComponent("lib")
        try "[package]\nname = \"native_goal_fixture\"\nversion = \"0.1.0\"\n[check]\ntrusted_host_dispatch = true\n".write(to: project.appendingPathComponent("harn.toml"), atomically: true, encoding: .utf8)
        func literal(_ value: String) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            return try XCTUnwrap(String(bytes: encoder.encode(value), encoding: .utf8))
        }
        let source = """
        import { set_session_goal } from \(try literal(library.appendingPathComponent("agent/session_goal").path))
        import { host_set_result } from \(try literal(library.appendingPathComponent("host/runtime").path))

        fn main(harness: Harness) {
          const goal = set_session_goal(harness.agent, \(try literal(manager.sessionGoalIdentifier())), "Original objective", {source: "user", acceptance_items: [{id: "known-original", text: "Preserve the original requirement", source: "user"}], verify_command: "test -f original-obsolete.txt", verify_command_source: "user"})
          host_set_result(harness, json_stringify(goal))
        }
        """
        let path = pipelines.appendingPathComponent("seed-original-goal.harn")
        try source.write(to: path, atomically: true, encoding: .utf8)
        let response: String?
        do {
            response = try await LightweightPipelineRunner(projectRoot: project.path).run(pipelinePath: path.path, pipelineName: "seed-original-goal", timeout: 20)
        } catch {
            XCTFail("seed-original-goal failed with its 20s budget: \(error.localizedDescription)")
            throw error
        }
        let data = try XCTUnwrap(response?.data(using: .utf8), "seed-original-goal completed without host.runtime.set_result")
        let goal = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(goal["objective"] as? String, "Original objective")
        XCTAssertEqual((goal["acceptance_items"] as? [[String: Any]])?.first?["id"] as? String, "known-original")
    }

    func testAfterTurnIntakeStartsANewPromptAndExecutesItsTool() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        try configureApprovedFixture(project: project, manager: manager, output: "first", question: true)
        XCTAssertTrue(manager.startTurn("Ask before the first edit", images: [], contentBlocks: []))
        try await waitUntil("the first turn's question") { manager.pendingPlannerQuestion != nil }
        let question = try XCTUnwrap(manager.pendingPlannerQuestion)
        let followUpID = UUID()
        let request = try CompanionSubmissionRequest(Submission(id: followUpID.uuidString, note: "After this turn", target: manager.companionTarget, attachments: []))
        let waiting = await request.admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { _ in }).value
        guard case .refused = waiting else { return XCTFail("the active task must retain the follow-up for a new prompt") }
        manager.submitPlannerAnswer(entryID: question.id, answer: "Proceed")
        try await waitUntil("the first turn's completion") { !manager.admittingTurn && !manager.isProcessing }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("notes.txt"), encoding: .utf8), "first")
        try await assertCanonicalAnswer(manager, project: project)
        try configureApprovedFixture(project: project, manager: manager, output: "follow-up", question: false)
        let admitted = await request.admit(to: manager, ownerIsCurrent: { true }, onCanonicalAcceptance: { _ in }).value
        XCTAssertEqual(admitted, .started)
        try await waitUntil("the follow-up's completion") { !manager.admittingTurn && !manager.isProcessing }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("notes.txt"), encoding: .utf8), "follow-up")
        XCTAssertEqual(try HarnCanonicalSessionStore(projectRoot: project).userMessages(callerID: followUpID.uuidString).count, 1, "the follow-up must be an authored prompt, not an injected audit-only queue row")
    }

    func testDelayedControlsForTheFirstProjectDoNotReleaseOrEditTheSecond() async throws {
        let firstProject = try makeProject()
        let first = try await makeManager(firstProject)
        defer { first.cancelCurrentOperation() }
        let workspaces = CompanionWorkspaces()
        workspaces.register(first)
        try configureApprovedFixture(project: firstProject, manager: first, output: "first-project", question: true)
        XCTAssertTrue(first.startTurn("Work on the first project", images: [], contentBlocks: []))
        try await waitUntil("the first project's real question") { first.pendingPlannerQuestion != nil }
        let firstQuestion = try XCTUnwrap(first.pendingPlannerQuestion)
        let firstTarget = first.companionTarget
        let firstExecution = first.executionGeneration
        let secondProject = try makeProject()
        let second = try await makeManager(secondProject)
        defer { second.cancelCurrentOperation() }
        workspaces.register(second)
        try configureApprovedFixture(project: secondProject, manager: second, output: "second-project", question: true)
        XCTAssertTrue(second.startTurn("Work on the second project", images: [], contentBlocks: []))
        try await waitUntil("the second project's real question") { second.pendingPlannerQuestion != nil }
        let secondQuestion = try XCTUnwrap(second.pendingPlannerQuestion)
        XCTAssertNotEqual(firstQuestion.id, secondQuestion.id)
        let owner = try XCTUnwrap(workspaces.conversation(for: firstTarget))
        XCTAssertTrue(owner === first)
        second.submitPlannerAnswer(entryID: firstQuestion.id, answer: "Proceed")
        XCTAssertEqual(second.pendingPlannerQuestion?.id, secondQuestion.id)
        let correction = try CompanionSubmissionRequest(Submission(id: UUID().uuidString, note: "Keep this correction in the first project", target: firstTarget, attachments: [.workIntent(.init(regionID: UUID(), revision: 1, mode: .correct))]))
        var accepted: Bool?
        let admission = await correction.admit(to: owner, ownerIsCurrent: { workspaces.conversation(for: firstTarget) === owner }, onCanonicalAcceptance: { accepted = $0 }).value
        XCTAssertEqual(admission, .started)
        owner.submitPlannerAnswer(entryID: firstQuestion.id, answer: "Proceed")
        try await waitUntil("the first project's real edit") { !first.admittingTurn && !first.isProcessing }
        XCTAssertEqual(accepted, true)
        XCTAssertEqual(try String(contentsOf: firstProject.appendingPathComponent("notes.txt"), encoding: .utf8), "first-project")
        _ = owner.cancelCurrentOperation(ifExecutionID: firstExecution)
        XCTAssertTrue(second.isProcessing)
        XCTAssertEqual(second.pendingPlannerQuestion?.id, secondQuestion.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondProject.appendingPathComponent("notes.txt").path), "the first project's delayed correction, answer, and stop must never affect the second")
        second.submitPlannerAnswer(entryID: secondQuestion.id, answer: "Proceed")
        try await waitUntil("the second project's own edit") { !second.admittingTurn && !second.isProcessing }
        XCTAssertEqual(try String(contentsOf: secondProject.appendingPathComponent("notes.txt"), encoding: .utf8), "second-project")
        try await assertCanonicalAnswer(first, project: firstProject)
        try await assertCanonicalAnswer(second, project: secondProject)
    }

    private func assertCanonicalAnswer(_ manager: ConversationManager, project: URL, answer: String = "Proceed") async throws {
        guard case .session(let sessionID) = manager.companionTarget.conversation else {
            return XCTFail("the question must belong to an authored runtime session")
        }
        let client = try await CompanionWorkspaces.canonicalClient(projectRoot: project.path)
        let recap = try await client.fetchCanonicalSessionRecap(sessionID: sessionID)
        let snapshot = try XCTUnwrap(recap.snapshot)
        let questions = snapshot.turns.flatMap(\.iterations).flatMap(\.tools).filter { $0.toolName == "ask_user" }
        XCTAssertEqual(questions.count, 1, "the real tool exchange must be present, not an empty projection")
        let question = try XCTUnwrap(questions.first)
        XCTAssertTrue(question.callObserved)
        XCTAssertTrue(question.resultObserved, "canonical exchanges: \(snapshot.turns.flatMap(\.iterations).flatMap(\.tools))")
        let expected: [ACPValue] = [.string(answer), .string("[result of ask_user]\n\(answer)\n[end of ask_user result]\n")]
        XCTAssertTrue(question.output.map(expected.contains) ?? false, "the exact selected answer must return through the canonical result in its native or text-channel representation")
    }

    func makeProject() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-native-notebook-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try #"{"name":"native-notebook","private":true,"scripts":{"test":"test -s notes.txt"}}"#.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "lockfileVersion: '9.0'\nimporters: {}\n".write(to: root.appendingPathComponent("pnpm-lock.yaml"), atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? await ExternalHarnRuntime().shutdown(workspaceRoot: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    func makeManager(_ project: URL) async throws -> ConversationManager {
        _ = try XCTUnwrap(HarnVMBridge.findBurinRuntimeBinary(),
                         "Native notebook acceptance requires a staged Burin runtime; build it with `./scripts/tui-cargo.sh build -p burin-tui-app --bin burin` and set BURIN_CLI_BINARY to that target's debug/burin.")
        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-native-sandbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
        let sandbox = sandboxRoot.appendingPathComponent("sandbox.json")
        try "{}\n".write(to: sandbox, atomically: true, encoding: .utf8)
        let previousSandbox = getenv("BURIN_SANDBOX_CONFIG").map { String(cString: $0) }
        guard setenv("BURIN_SANDBOX_CONFIG", sandbox.path, 1) == 0 else {
            try? FileManager.default.removeItem(at: sandboxRoot)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        addTeardownBlock {
            if let previousSandbox {
                setenv("BURIN_SANDBOX_CONFIG", previousSandbox, 1)
            } else {
                unsetenv("BURIN_SANDBOX_CONFIG")
            }
            try? FileManager.default.removeItem(at: sandboxRoot)
        }
        await NotebookProbe.preserveModelSelection(in: self)
        let previous = try PropertyListSerialization.data(fromPropertyList: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain), format: .binary, options: 0)
        addTeardownBlock {
            let restored = try PropertyListSerialization.propertyList(from: previous, options: [], format: nil) as? [String: Any] ?? [:]
            UserDefaults.standard.setVolatileDomain(restored, forName: UserDefaults.argumentDomain)
        }
        UserDefaults.standard.setVolatileDomain(["burin_approvalMode": ApprovalMode.fullAuto.rawValue, "burin_cmdAllowedCommands": [String]()], forName: UserDefaults.argumentDomain)
        _ = WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: project.path)
        await ChatHistoryService.shared.configure(projectRoot: project.path)
        _ = ChatHistoryService.shared.createConversation(title: "Native drawing acceptance")
        let defaults = try XCTUnwrap(TestUserDefaults.suite("NativeNotebookAcceptance-\(UUID())"))
        let manager = ConversationManager(defaults: defaults)
        manager.configure(apiKey: "", projectRoot: project.path)
        addTeardownBlock { await MainActor.run { manager.workspaceRuntime.retire() } }
        try await NotebookProbe.selectOpenAIModel("gpt-6-luna", for: manager)
        return manager
    }

    func configureApprovedFixture(project: URL, manager: ConversationManager, output: String, question: Bool, editArguments: [String: Any]? = nil, verify: Bool = true, verificationCommand: String? = nil) throws {
        let completionDetail = verificationCommand == nil
            ? "The requested edit exists and the project verifier passed."
            : "The requested edit exists. The optional Swift check was declined and did not run."
        var rows: [[String: Any]] = [
            ["schemaVersion": 1, "strictScopes": false],
            ["id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "ok"],
            ["id": "completion", "scope": "completion.judge", "consume": "sticky", "match": "*", "text": "{\"verdict\":\"done\",\"detail\":\"\(completionDetail)\"}"]
        ]
        if question {
            rows.append(["id": "ask", "scope": "agent.main", "consume": "once", "match": "*", "text": "Waiting for your choice.", "tool_calls": [["name": "ask_user", "arguments": ["question": "Proceed with the notes edit?", "options": ["Proceed", "Stop"]]]]])
        }
        rows.append(["id": "edit", "scope": "agent.main", "consume": "once", "match": "*", "text": "Writing notes.", "tool_calls": [["name": "edit", "arguments": editArguments ?? ["action": "create", "path": "notes.txt", "content": output, "overwrite": true]]]])
        if verify {
            let arguments = verificationCommand.map { ["command": $0] } ?? ["intent": "test"]
            rows.append(["id": "verify", "scope": "agent.main", "consume": "once", "match": "*", "text": "Checking notes.", "tool_calls": [["name": "run", "arguments": arguments]]])
        }
        let finalReply = verificationCommand == nil
            ? "Completed.\n\n##DONE##"
            : "Applied the edit. The optional Swift check was declined and did not run.\n\n##DONE##"
        rows.append(["id": "done", "scope": "agent.main", "consume": "sticky", "match": "*", "text": finalReply])
        let lines = try rows.map { row in
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            return try XCTUnwrap(String(data: data, encoding: .utf8))
        }
        let path = project.appendingPathComponent("native-notebook-fixture.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
        TestbenchRunSettingsStore.shared.configure(projectRoot: project.path)
        TestbenchRunSettingsStore.shared.setMockFixturePath(path.path)
        TestbenchRunSettingsStore.shared.setMode(.mock)
        manager.pendingPlanApproval = true
    }

    func waitUntil(_ label: String, timeout: TimeInterval = 120, condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition() {
            guard Date() < deadline else { throw NSError(domain: "NativeNotebookAcceptance", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(label)"]) }
            try await Task.sleep(for: .milliseconds(50))
        }
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
}
