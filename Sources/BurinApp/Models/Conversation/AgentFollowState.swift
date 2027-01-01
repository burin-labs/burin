//
//  AgentFollowState.swift
//  burin
//
//  Single-user follow-the-agent state. It observes the canonical transcript
//  store and derives editor navigation from visible tool-call metadata only.
//

import Foundation
import BurinCore

struct AgentFollowObservation: Identifiable, Equatable {
    let id: String
    let toolCallID: String
    let toolName: String
    let toolKind: ACPToolKind?
    let filePath: String
    let displayPath: String
    let line: Int?
    let column: Int?
    let selection: ClosedRange<Int>?
    let createdAt: Date

    var cursorLine: Int {
        max(line ?? 1, 1)
    }

    var cursorColumn: Int {
        max(column ?? 1, 1)
    }

    var locationLabel: String {
        guard let line else { return displayPath }
        return "\(displayPath):\(line)"
    }

    var toolLabel: String {
        toolKind?.rawValue ?? toolName
    }
}

@MainActor
final class AgentFollowState: ObservableObject {
    static let followDefaultsKey = "burin.followAgent.enabled"
    static let autoOpenDefaultsKey = "burin.followAgent.autoOpen"
    static let maxBreadcrumbs = 8

    @Published var isFollowing: Bool {
        didSet {
            defaults.set(isFollowing, forKey: Self.followDefaultsKey)
            if isFollowing, let currentObservation {
                broadcastAwareness(currentObservation)
                if autoOpen {
                    open(currentObservation)
                }
            }
        }
    }
    @Published var autoOpen: Bool {
        didSet {
            defaults.set(autoOpen, forKey: Self.autoOpenDefaultsKey)
            if isFollowing, autoOpen, let currentObservation {
                open(currentObservation)
            }
        }
    }
    @Published private(set) var currentObservation: AgentFollowObservation?
    @Published private(set) var breadcrumbs: [AgentFollowObservation] = []

    private var projectRoot: String
    private weak var conversation: ConversationManager?
    private let defaults: UserDefaults
    private var transcriptStore: TranscriptStore?
    private var subscriptionTask: Task<Void, Never>?
    private var seenObservationIDs: Set<String> = []

    init(projectRoot: String, conversation: ConversationManager? = nil, defaults: UserDefaults = .standard) {
        self.conversation = conversation
        self.projectRoot = projectRoot
        self.defaults = defaults
        self.isFollowing = defaults.bool(forKey: Self.followDefaultsKey)
        if defaults.object(forKey: Self.autoOpenDefaultsKey) == nil {
            self.autoOpen = true
        } else {
            self.autoOpen = defaults.bool(forKey: Self.autoOpenDefaultsKey)
        }
    }

    deinit {
        subscriptionTask?.cancel()
    }

    func attach(to store: TranscriptStore) {
        guard transcriptStore !== store else { return }
        transcriptStore = store
        subscriptionTask?.cancel()
        let stream = store.subscribe()
        subscriptionTask = Task { [weak self, stream] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                self?.receive(event)
            }
        }
        ingest(entries: store.entries, activatesFollow: false)
    }

    func updateProjectRoot(_ projectRoot: String) {
        self.projectRoot = projectRoot
    }

    @discardableResult
    func ingest(entry: TranscriptEntry) -> Bool {
        guard case .toolCall(let toolCall) = entry else { return false }
        return ingest(toolCall: toolCall)
    }

    @discardableResult
    func ingest(toolCall: ToolCallEntry) -> Bool {
        ingest(toolCall: toolCall, activatesFollow: true)
    }

    @discardableResult
    private func ingest(toolCall: ToolCallEntry, activatesFollow: Bool) -> Bool {
        let observations = observations(from: toolCall)
        var recorded = false
        for observation in observations where !seenObservationIDs.contains(observation.id) {
            seenObservationIDs.insert(observation.id)
            record(observation, activatesFollow: activatesFollow)
            recorded = true
        }
        return recorded
    }

    func open(_ observation: AgentFollowObservation, isFromPerson: Bool = false) {
        currentObservation = observation
        // Without its chat there is no window to show the file in.
        guard let conversation else { return }
        NotificationCenter.default.post(
            name: .openFileInEditor,
            object: conversation,
            userInfo: [
                "filePath": observation.filePath,
                "source": "agent_follow",
                "toolCallID": observation.toolCallID,
                Notification.isFromPerson: isFromPerson
            ]
        )
        guard let line = observation.line else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            let payload: [String: Any] = [
                "filePath": observation.filePath,
                "line": line,
                "source": "agent_follow",
                "toolCallID": observation.toolCallID
            ]
            NotificationCenter.default.post(name: .editorScrollToLine, object: nil, userInfo: payload)
            NotificationCenter.default.post(name: .editorFlashLine, object: nil, userInfo: payload)
        }
    }

    func clear() {
        currentObservation = nil
        breadcrumbs = []
        seenObservationIDs = []
    }

    private func receive(_ event: TranscriptStoreEvent) {
        switch event {
        case .appended(let entry), .updated(_, let entry):
            ingest(entry: entry)
        case .removed:
            break
        case .cleared:
            clear()
        }
    }

    private func ingest(entries: [TranscriptEntry], activatesFollow: Bool) {
        for entry in entries {
            guard case .toolCall(let toolCall) = entry else { continue }
            ingest(toolCall: toolCall, activatesFollow: activatesFollow)
        }
    }

    private func record(_ observation: AgentFollowObservation, activatesFollow: Bool) {
        currentObservation = observation
        breadcrumbs.removeAll { $0.filePath == observation.filePath }
        breadcrumbs.insert(observation, at: 0)
        if breadcrumbs.count > Self.maxBreadcrumbs {
            breadcrumbs.removeLast(breadcrumbs.count - Self.maxBreadcrumbs)
        }

        guard activatesFollow, isFollowing else { return }
        broadcastAwareness(observation)
        if autoOpen {
            open(observation)
        }
    }

    private func broadcastAwareness(_ observation: AgentFollowObservation) {
        var userInfo: [String: Any] = [
            "type": "peer_awareness",
            "userId": "agent:\(observation.toolCallID)",
            "name": "Agent",
            "color": "#7C3AED",
            "filePath": observation.filePath,
            "toolCallID": observation.toolCallID,
            "cursor": [
                "line": observation.cursorLine,
                "col": observation.cursorColumn
            ]
        ]
        if let selection = observation.selection {
            userInfo["selection"] = [
                "anchor": selection.lowerBound,
                "head": selection.upperBound
            ]
        }
        NotificationCenter.default.post(name: .agentCursorPresence, object: nil, userInfo: userInfo)
    }

    private func observations(from toolCall: ToolCallEntry) -> [AgentFollowObservation] {
        guard isNavigationTool(toolCall) else { return [] }
        let paths = extractedPaths(from: toolCall)
        guard !paths.isEmpty else { return [] }
        let line = extractedLine(from: toolCall.rawInput)
        let column = extractedColumn(from: toolCall.rawInput)
        let selection = extractedSelection(from: toolCall.rawInput)

        return paths.map { path in
            let resolved = resolvePath(path)
            let display = displayPath(for: resolved)
            let id = [
                toolCall.id,
                resolved,
                line.map(String.init) ?? "",
                column.map(String.init) ?? "",
                selection.map { "\($0.lowerBound)-\($0.upperBound)" } ?? ""
            ].joined(separator: "|")
            return AgentFollowObservation(
                id: id,
                toolCallID: toolCall.id,
                toolName: toolCall.name,
                toolKind: toolCall.kind,
                filePath: resolved,
                displayPath: display,
                line: line,
                column: column,
                selection: selection,
                createdAt: toolCall.startedAt
            )
        }
    }

    private func isNavigationTool(_ toolCall: ToolCallEntry) -> Bool {
        if let kind = toolCall.kind {
            switch kind {
            case .read, .edit, .delete, .move, .search:
                return true
            case .execute, .think, .fetch, .other:
                return false
            }
        }
        let name = toolCall.name.lowercased()
        return [
            "look",
            "read",
            "search",
            "edit",
            "write",
            "delete",
            "move"
        ].contains(name)
    }

    private func extractedPaths(from toolCall: ToolCallEntry) -> [String] {
        let candidates = pathCandidates(from: toolCall.rawInput)
        return uniqueValidPaths(candidates)
    }

    private func pathCandidates(from value: ACPValue?) -> [String] {
        guard let value else { return [] }
        switch value {
        case .string(let text):
            return looksLikePath(text) ? [text] : []
        case .object(let object):
            return pathCandidates(from: object)
        case .array(let values):
            return values.flatMap(pathCandidates)
        case .null, .bool, .int, .double:
            return []
        }
    }

    private func pathCandidates(from object: [String: ACPValue]) -> [String] {
        let scalarKeys = [
            "path",
            "file",
            "filePath",
            "filepath",
            "target",
            "targetPath",
            "target_file",
            "source",
            "destination"
        ]
        let listKeys = [
            "paths",
            "files",
            "target_paths",
            "targetFiles",
            "changed_files"
        ]
        var candidates: [String] = []
        for key in scalarKeys {
            if let value = object[key]?.stringValue {
                candidates.append(value)
            }
        }
        for key in listKeys {
            candidates.append(contentsOf: pathCandidates(from: object[key]))
        }
        return candidates
    }

    private func uniqueValidPaths(_ candidates: [String]) -> [String] {
        var seen: Set<String> = []
        var paths: [String] = []
        for candidate in candidates {
            let path = sanitizedPath(candidate)
            guard let path, !seen.contains(path) else { continue }
            seen.insert(path)
            paths.append(path)
        }
        return paths
    }

    private func sanitizedPath(_ candidate: String) -> String? {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 4096,
              !trimmed.contains("\n"),
              !trimmed.contains("://"),
              looksLikePath(trimmed)
        else {
            return nil
        }
        return trimmed
    }

    private func looksLikePath(_ text: String) -> Bool {
        text.contains("/")
            || text.hasPrefix(".")
            || text.hasPrefix("~")
            || text.contains(".")
    }

    private func resolvePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        guard !projectRoot.isEmpty else { return expanded }
        return URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(expanded)
            .standardizedFileURL
            .path
    }

    private func displayPath(for path: String) -> String {
        guard !projectRoot.isEmpty else { return path }
        let root = URL(fileURLWithPath: projectRoot).standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count))
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func extractedLine(from value: ACPValue?) -> Int? {
        intValue(forAnyOf: ["line", "lineNumber", "line_number", "startLine", "start_line"], in: value)
            ?? intValue(forAnyOf: ["line", "startLine", "start_line"], in: value?["range"])
    }

    private func extractedColumn(from value: ACPValue?) -> Int? {
        intValue(forAnyOf: ["column", "col", "character", "startColumn", "start_column"], in: value)
            ?? intValue(forAnyOf: ["column", "col", "character", "startColumn", "start_column"], in: value?["range"])
    }

    private func extractedSelection(from value: ACPValue?) -> ClosedRange<Int>? {
        guard let range = value?["range"] ?? value?["selection"] else { return nil }
        let start = intValue(forAnyOf: ["startLine", "start_line", "line", "anchor"], in: range)
        let end = intValue(forAnyOf: ["endLine", "end_line", "head"], in: range)
        guard let start, let end else { return nil }
        return min(start, end)...max(start, end)
    }

    private func intValue(forAnyOf keys: [String], in value: ACPValue?) -> Int? {
        guard let object = value?.objectValue else { return nil }
        for key in keys {
            if let int = object[key]?.intValue {
                return int
            }
        }
        return nil
    }
}
