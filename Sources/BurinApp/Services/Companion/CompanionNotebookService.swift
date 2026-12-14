import BurinCompanionKit
import BurinCore
import Foundation
import CryptoKit

@MainActor
enum CompanionNotebookService {
    static let visualStyleVersion = 1
    private struct StoredSketch: Decodable {
        let pages: [StoredPage]
    }
    private struct StoredPage: Decodable {
        let index: Int
        let width: Double
        let height: Double
        let strokes: [StrokeSummary]
        let recognizedText: [TextRegion]
    }

    static func submission(from content: UserTurnContent, target: CompanionTarget, id: String) throws -> Submission? {
        let decoder = JSONDecoder()
        var attachments: [Attachment] = []
        let images = content.blocks.compactMap { block -> Data? in
            guard block["type"]?.stringValue == "image", let encoded = block["base64"]?.stringValue else { return nil }
            return Data(base64Encoded: encoded)
        }
        for block in content.blocks {
            guard let resource = block["resource"], let text = resource["text"]?.stringValue else { continue }
            switch resource["mimeType"]?.stringValue {
            case WorkIntent.mediaType:
                attachments.append(.workIntent(try decoder.decode(WorkIntent.self, from: Data(text.utf8))))
            case Sketch.mediaType:
                let stored = try decoder.decode(StoredSketch.self, from: Data(text.utf8))
                guard stored.pages.count == images.count else { throw CocoaError(.coderReadCorrupt) }
                attachments.append(.sketch(Sketch(pages: zip(stored.pages, images).map { page, png in
                    SketchPage(index: page.index, width: page.width, height: page.height, png: png, strokes: page.strokes, recognizedText: page.recognizedText)
                })))
            default: continue
            }
        }
        guard attachments.contains(where: { if case .workIntent = $0 { return true }; return false }) else { return nil }
        return Submission(id: id, note: content.prompt, projectID: target.projectID, target: target, attachments: attachments)
    }

    static func retainedReply(submission: Submission, conversation: ConversationManager, recap: HarnSessionRecapSnapshot) async throws -> CompanionIllustration {
        guard let target = submission.target, case .session(let sessionID) = target.conversation,
              sessionID == recap.sessionId, !recap.source.events.isEmpty else { throw CocoaError(.coderReadCorrupt) }
        let key = try replyVariant(submission: submission, conversation: conversation, recap: recap)
        let directory = URL(fileURLWithPath: target.projectID).appendingPathComponent(".burin/companion-replies", isDirectory: true)
        let path = directory.appendingPathComponent("\(key).json")
        if FileManager.default.fileExists(atPath: path.path) {
            let retained = try JSONDecoder().decode(CompanionIllustration.self, from: Data(contentsOf: path))
            guard retained.target == target, retained.sourceHash == recap.projectionHash else { throw CocoaError(.coderReadCorrupt) }
            try retained.drawing.validate()
            return retained
        }
        var reply = try await draw(submission: submission, conversation: conversation, recap: recap)
        try Task.checkCancellation()
        reply.id = "recap:\(key)"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(reply).write(to: path, options: .atomic)
        return reply
    }

    /// One identity for both persistent caching and in-flight coalescing. The
    /// request digest includes the original ink, anchors, and region revision.
    static func replyVariant(submission: Submission, conversation: ConversationManager, recap: HarnSessionRecapSnapshot) throws -> String {
        guard let target = submission.target, case .session(let sessionID) = target.conversation,
              sessionID == recap.sessionId else { throw CocoaError(.coderReadCorrupt) }
        let requestDigest = try CompanionSubmissionRequest.fingerprint(submission)
        let model = conversation.provider?.modelId ?? ""
        let provider = conversation.provider?.harnProviderName ?? ""
        let variant = "\(visualStyleVersion):\(sessionID):\(recap.projectionHash):\(requestDigest):\(provider):\(model)"
        return SHA256.hash(data: Data(variant.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    struct Output: Decodable {
        let drawing: NotebookDrawing
        let model: String
        let costUSD: Double?
    }

    static func draw(submission: Submission, conversation: ConversationManager, recap: HarnSessionRecapSnapshot? = nil) async throws -> CompanionIllustration {
        guard let target = submission.target,
              let intent = submission.attachments.compactMap({ attachment -> WorkIntent? in
                  if case .workIntent(let intent) = attachment { return intent }
                  return nil
              }).first else { throw CocoaError(.validationMissingMandatoryProperty) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let route = await HarnLLMEnvironment.resolve(providerName: conversation.provider?.harnProviderName, modelName: conversation.provider?.modelId, projectRoot: target.projectID)
        let request: [String: HarnValue] = [
            "note": .string(submission.note ?? ""),
            "attachments": .list(submission.attachments.map { .string($0.manifestJSON()) })
        ]
        var input: [String: HarnValue] = [
            "request": .dict(request),
            "images": .list(submission.images.map { .dict(["type": .string("image"), "base64": .string($0.base64EncodedString()), "media_type": .string("image/png")]) }),
            "route": .dict(["model": .string(route.route.modelID), "provider": .string(route.route.runtimeProvider)])
        ]
        if let recap {
            input["facts"] = HarnValue.fromACPValue(try JSONDecoder().decode(ACPValue.self, from: encoder.encode(recap)))
        }
        let runner = LightweightPipelineRunner(projectRoot: target.projectID, extraEnvironment: route.environment)
        guard let output = try? await runner.run(pipeline: "companion/notebook", input: .dict(input), timeout: 45),
              let data = output.data(using: .utf8) else { throw LocalAgentServerError.transport("The visual reply is unavailable. Your notebook and task controls are still usable.") }
        let result = try JSONDecoder().decode(Output.self, from: data)
        try result.drawing.validate()
        let sourceHash = try recap?.projectionHash ?? CompanionSubmissionRequest.fingerprint(submission)
        guard !sourceHash.isEmpty else { throw CocoaError(.coderReadCorrupt) }
        var reply = CompanionIllustration(id: submission.id, target: target, regionID: intent.regionID, revision: intent.revision, sourceHash: sourceHash, sourceEventIDs: recap?.source.events.map(\.eventId) ?? [], drawing: result.drawing, model: result.model, costUSD: result.costUSD)
        if let recap {
            reply.evidence = evidence(from: recap)
        }
        return reply
    }

    static func evidence(from recap: HarnSessionRecapSnapshot) -> NotebookEvidence {
        let tools = recap.turns.last?.iterations.flatMap(\.tools) ?? []
        return NotebookEvidence(
            state: recap.turns.last?.state.rawValue ?? "unknown",
            verifiedPaths: Array(Set(tools.compactMap(\.verification).flatMap(\.verifiedPaths))).sorted(),
            pending: recap.coverage.pending,
            unassigned: recap.coverage.unassigned,
            observedTools: tools.count,
            failedTools: tools.filter { $0.state == .failed }.map { $0.toolName ?? $0.toolCallId },
            truncated: recap.coverage.truncated
        )
    }

    static func cachedReplies(for target: CompanionTarget) throws -> [CompanionIllustration] {
        let directory = URL(fileURLWithPath: target.projectID).appendingPathComponent(".burin/companion-replies", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let replies = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.pathExtension == "json" }
            .compactMap { path -> (Date, CompanionIllustration)? in
                let reply = try JSONDecoder().decode(CompanionIllustration.self, from: Data(contentsOf: path))
                guard reply.target == target else { return nil }
                try reply.drawing.validate()
                let modified = try path.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
                return (modified, reply)
            }
        return replies.sorted { $0.0 < $1.0 }.suffix(24).map(\.1)
    }
}
