import Foundation
import BurinCore

struct HarnSessionHistorySignature: Equatable {
    var sessionId: String?
    var lastEventId: String?
    var projectionId: String?
    var projectionHash: String?
    var projectionPrefixHash: String?

    var hasProjectionSignature: Bool {
        projectionId != nil || projectionHash != nil || projectionPrefixHash != nil
    }
}

extension HarnSessionInspector {
    static func runView(path: String, projectRoot: String) -> HarnRunView? {
        guard !path.isEmpty, !projectRoot.isEmpty else { return nil }
        if let view = persistedRunView(path: path, projectRoot: projectRoot) {
            return view
        }
        return try? HarnRunSessionViewLoader().runView(path: path, projectRoot: projectRoot)
    }

    static func visibleTextFromRunView(path: String, projectRoot: String) -> String? {
        runView(path: path, projectRoot: projectRoot)
            .flatMap { sanitizedVisibleText($0.visibleText ?? "") }
            .nilIfEmpty
    }

    static func sessionIDFromRunView(path: String, projectRoot: String) -> String? {
        runView(path: path, projectRoot: projectRoot)?.run.sessionId?.nilIfEmpty
    }

    static func historySignatureFromRunView(path: String, projectRoot: String) -> HarnSessionHistorySignature? {
        guard let view = runView(path: path, projectRoot: projectRoot) else { return nil }
        return historySignature(from: view)
    }

    static func historySignature(from view: HarnRunView) -> HarnSessionHistorySignature {
        HarnSessionHistorySignature(
            sessionId: view.run.sessionId?.nilIfEmpty,
            lastEventId: view.projection.lastEventId.map(String.init),
            projectionId: view.projection.projectionId.nilIfEmpty,
            projectionHash: view.projection.projectionHash?.nilIfEmpty,
            projectionPrefixHash: view.projection.prefixHash?.nilIfEmpty
        )
    }

    static func metadataFromRunView(path: String, projectRoot: String) -> HarnSessionMetadata? {
        guard let view = runView(path: path, projectRoot: projectRoot) else { return nil }
        return metadata(from: view, persistedPath: path)
    }

    static func metadata(from view: HarnRunView, persistedPath: String) -> HarnSessionMetadata {
        let visibleText = sanitizedVisibleText(view.visibleText ?? "").nilIfEmpty
        return HarnSessionMetadata(
            persistedPath: view.run.runPath?.nilIfEmpty ?? persistedPath,
            status: view.run.status.nilIfEmpty,
            workflow: view.run.workflowName?.nilIfEmpty ?? view.run.workflowId.nilIfEmpty,
            recipeName: nil,
            recipeSummary: view.transcript.summary?.nilIfEmpty,
            task: view.run.task.nilIfEmpty,
            summary: view.transcript.summary?.nilIfEmpty,
            visibleText: visibleText,
            transcriptState: view.run.status.nilIfEmpty,
            messageCount: Int(view.transcript.messageCount),
            eventCount: Int(view.transcript.eventCount),
            assetCount: Int(view.metadata.artifactCount),
            delegatedTaskCount: Int(view.metadata.childRunCount),
            usage: HarnSessionUsage(view.usage)
        )
    }

    static func runtimeMessages(from view: HarnRunView) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        if let task = view.run.task.nilIfEmpty {
            messages.append(["role": "user", "content": task])
        }
        if let visibleText = sanitizedVisibleText(view.visibleText ?? "").nilIfEmpty {
            messages.append(["role": "assistant", "content": visibleText])
        }
        return messages
    }

    static func chatEntries(from view: HarnRunView) -> [ChatEntry] {
        var entries: [ChatEntry] = []
        if let task = view.run.task.nilIfEmpty {
            var entry = ChatEntry(kind: .userMessage, text: task)
            entry.origin = .transcript
            entry.stream = .conversation
            entry.timestamp = parsedTimestamp(view.run.startedAt) ?? entry.timestamp
            entries.append(entry)
        }
        if let visibleText = sanitizedVisibleText(view.visibleText ?? "").nilIfEmpty {
            let kind: ChatEntryKind = PlannerPlanParser.parse(visibleText) == nil ? .assistantText : .plannerPlan
            var entry = ChatEntry(kind: kind, text: visibleText)
            entry.origin = .transcript
            entry.stream = .conversation
            entry.timestamp = parsedTimestamp(view.run.finishedAt ?? view.run.startedAt) ?? entry.timestamp
            entries.append(entry)
        }
        return entries
    }

    private static func parsedTimestamp(_ value: String?) -> Date? {
        guard let value = value?.nilIfEmpty else { return nil }
        if let date = ISO8601DateFormatter().date(from: value) {
            return date
        }
        if let seconds = Double(value) {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    private static func persistedRunView(path: String, projectRoot: String) -> HarnRunView? {
        let resolvedPath: String
        if path.hasPrefix("/") {
            resolvedPath = path
        } else {
            resolvedPath = (projectRoot as NSString).appendingPathComponent(path)
        }
        guard let data = FileManager.default.contents(atPath: resolvedPath) else { return nil }
        return try? HarnRunView.decodeV1(data)
    }
}
