//
//  HandoffEnvelope.swift
//  BurinApp
//

import Foundation
import BurinCore

struct HandoffEnvelope: Codable, Equatable {
    static let defaultKind = "ide_cross_repo_handoff"

    let kind: String
    let summary: String
    let filesTouched: [String]
    let evidenceRefs: [HandoffEvidenceRef]
    let openQuestions: [String]
    let allowedSideEffects: [String]
    let sourceSessionID: String
    let sourceAnchor: HandoffWorkspaceAnchor
    let targetAnchor: HandoffWorkspaceAnchor
    let editorLocation: HandoffEditorLocation?
    let createdAt: Date

    init(
        kind: String = Self.defaultKind,
        summary: String,
        filesTouched: [String] = [],
        evidenceRefs: [HandoffEvidenceRef] = [],
        openQuestions: [String] = [],
        allowedSideEffects: [String] = [],
        sourceSessionID: String,
        sourceAnchor: HandoffWorkspaceAnchor,
        targetAnchor: HandoffWorkspaceAnchor,
        editorLocation: HandoffEditorLocation? = nil,
        createdAt: Date = Date()
    ) {
        self.kind = kind
        self.summary = summary
        self.filesTouched = filesTouched
        self.evidenceRefs = evidenceRefs
        self.openQuestions = openQuestions
        self.allowedSideEffects = allowedSideEffects
        self.sourceSessionID = sourceSessionID
        self.sourceAnchor = sourceAnchor
        self.targetAnchor = targetAnchor
        self.editorLocation = editorLocation
        self.createdAt = createdAt
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case kind, summary, filesTouched, evidenceRefs, openQuestions, allowedSideEffects, sourceSessionID,
            sourceAnchor, targetAnchor, editorLocation, createdAt
    }

    var targetPrimaryPath: String {
        targetAnchor.primary
    }

    var sourcePrimaryPath: String {
        sourceAnchor.primary
    }

    func deepLinkURL() throws -> URL {
        let data = try Self.encoder.encode(self)
        let encoded = data.base64EncodedString()
        var components = URLComponents()
        components.scheme = "burin"
        components.host = "handoff"
        components.path = "/"
        components.queryItems = [URLQueryItem(name: "envelope", value: encoded)]
        guard let url = components.url else {
            throw HandoffEnvelopeURLCodecError.invalidURL
        }
        return url
    }

    func acpValue() throws -> ACPValue {
        let data = try Self.encoder.encode(self)
        let json = try JSONSerialization.jsonObject(with: data)
        guard let value = ACPValue(jsonObject: json) else {
            throw HandoffEnvelopeSerializationError.invalidJSON
        }
        return value
    }

    static func decode(fromDeepLink url: URL) throws -> HandoffEnvelope? {
        guard url.scheme == "burin", url.host == "handoff" else {
            return nil
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let encoded = components.queryItems?.first(where: { $0.name == "envelope" })?.value,
              !encoded.isEmpty else {
            throw HandoffEnvelopeURLCodecError.missingEnvelope
        }
        guard let data = Data(base64Encoded: encoded) ?? Data(base64URLEncoded: encoded) else {
            throw HandoffEnvelopeURLCodecError.invalidBase64
        }
        let envelope = try decoder.decode(HandoffEnvelope.self, from: data)
        guard envelope.kind == Self.defaultKind else {
            throw HandoffEnvelopeURLCodecError.invalidKind(envelope.kind)
        }
        return envelope
    }

    func seedMessage() -> String {
        let prettyJSON = (try? String(data: Self.prettyEncoder.encode(self), encoding: .utf8)) ?? "{}"
        var lines = [
            "Handoff context received from another Burin Code window.",
            "",
            "Summary:",
            summary,
            "",
            "Source session: \(sourceSessionID)",
            "Source workspace: \(sourceAnchor.primary)",
            "Target workspace: \(targetAnchor.primary)"
        ]

        if let editorLocation {
            lines += ["", "Editor location:", editorLocation.displayText]
        }
        if !filesTouched.isEmpty {
            lines += ["", "Files touched:"]
            lines += filesTouched.map { "- \($0)" }
        }
        if !openQuestions.isEmpty {
            lines += ["", "Open questions:"]
            lines += openQuestions.map { "- \($0)" }
        }
        if !allowedSideEffects.isEmpty {
            lines += ["", "Allowed side effects:"]
            lines += allowedSideEffects.map { "- \($0)" }
        }
        lines += [
            "",
            "Structured handoff envelope JSON:",
            "```json",
            prettyJSON,
            "```"
        ]
        return lines.joined(separator: "\n")
    }

    func reminderEntry() -> ReminderEntry {
        ReminderEntry(
            body: seedMessage(),
            tags: ["handoff", "workspace_anchor"],
            source: "burin-code",
            roleHint: "system",
            dedupeKey: "handoff/\(sourceSessionID)/\(targetAnchor.primary)"
        )
    }

    func reminderSpec() -> ReminderSpec {
        ReminderSpec(
            contentOrigin: .host,
            body: seedMessage(),
            tags: ["handoff", "workspace_anchor"],
            dedupeKey: "handoff/\(sourceSessionID)/\(targetAnchor.primary)",
            preserveOnCompact: true,
            propagate: .session,
            roleHint: .system
        )
    }

    func handoffEventEntry() -> HandoffEventEntry {
        let eventID = Self.stableEventID(
            sourceSessionID: sourceSessionID,
            targetPath: targetAnchor.primary,
            createdAt: createdAt
        )
        return HandoffEventEntry(
            artifactID: eventID,
            handoff: AgentHandoffArtifact(
                kind: kind,
                id: eventID,
                parentRunID: sourceSessionID,
                sourcePersona: "Burin Code",
                target: AgentHandoffTarget(
                    kind: "workspace",
                    id: targetAnchor.primary,
                    label: URL(fileURLWithPath: targetAnchor.primary, isDirectory: true).lastPathComponent,
                    uri: URL(fileURLWithPath: targetAnchor.primary, isDirectory: true).absoluteString
                ),
                task: summary,
                reason: "Opened in a new Burin Code window with a typed workspace handoff envelope.",
                evidenceRefs: evidenceRefs.map(\.agentEvidenceRef),
                filesOrEntitiesTouched: filesTouched,
                openQuestions: openQuestions,
                allowedSideEffects: allowedSideEffects,
                createdAt: ISO8601DateFormatter().string(from: createdAt)
            ),
            createdAt: createdAt
        )
    }

    private static func stableEventID(
        sourceSessionID: String,
        targetPath: String,
        createdAt: Date
    ) -> String {
        let raw = "\(sourceSessionID)-\(targetPath)-\(createdAt.timeIntervalSince1970)"
        let safe = raw.map { character in
            character.isLetter || character.isNumber ? character : "-"
        }
        return "ide-handoff-\(String(safe).prefix(96))"
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static let prettyEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

struct HandoffEditorLocation: Codable, Equatable {
    let file: String
    let line: Int?
    let column: Int?
    let selection: HandoffEditorSelection?

    init(
        file: String,
        line: Int? = nil,
        column: Int? = nil,
        selection: HandoffEditorSelection? = nil
    ) {
        self.file = file
        self.line = line
        self.column = column
        self.selection = selection
    }

    var displayText: String {
        var text = file
        if let line {
            text += ":\(line)"
            if let column {
                text += ":\(column)"
            }
        }
        if let selection {
            text += " (selection \(selection.start.line):\(selection.start.column)-\(selection.end.line):\(selection.end.column))"
        }
        return text
    }

    func resolvedFilePath(in anchor: HandoffWorkspaceAnchor) -> String? {
        let candidate: String
        if file.hasPrefix("/") {
            candidate = (file as NSString).standardizingPath
        } else {
            candidate = ((anchor.primary as NSString).appendingPathComponent(file) as NSString).standardizingPath
        }
        let allowedRoots = ([anchor.primary] + anchor.additionalRoots.map(\.path))
            .map { ($0 as NSString).standardizingPath }
        guard allowedRoots.contains(where: { Self.contains(candidate, in: $0) }) else {
            return nil
        }
        return candidate
    }

    func resolvedRegularFilePath(in anchor: HandoffWorkspaceAnchor) -> String? {
        guard let path = resolvedFilePath(in: anchor) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        return path
    }

    func openState(filePath: String, fileContents: String) -> HandoffEditorOpenState {
        let effectiveLine = (line ?? selection?.start.line).map { max(1, $0) }
        let effectiveColumn = effectiveLine.map { _ in max(1, column ?? selection?.start.column ?? 1) }
        return HandoffEditorOpenState(
            filePath: filePath,
            line: effectiveLine,
            column: effectiveColumn,
            selectionRanges: selectionRanges(in: fileContents)
        )
    }

    func openState(in anchor: HandoffWorkspaceAnchor, fileContents: String) -> HandoffEditorOpenState? {
        guard let path = resolvedRegularFilePath(in: anchor) else { return nil }
        return openState(filePath: path, fileContents: fileContents)
    }

    func selectionRanges(in text: String) -> [NSRange] {
        let nsText = text as NSString
        if let selection {
            let start = selection.start.location(in: nsText)
            let end = selection.end.location(in: nsText)
            return [NSRange(location: min(start, end), length: abs(end - start))]
        }
        guard let line else { return [] }
        let location = HandoffEditorPosition(line: line, column: column ?? 1).location(in: nsText)
        return [NSRange(location: location, length: 0)]
    }

    private static func contains(_ path: String, in root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

struct HandoffEditorOpenState: Equatable {
    let filePath: String
    let line: Int?
    let column: Int?
    let selectionRanges: [NSRange]
}

struct HandoffEditorSelection: Codable, Equatable {
    let start: HandoffEditorPosition
    let end: HandoffEditorPosition
}

struct HandoffEditorPosition: Codable, Equatable {
    let line: Int
    let column: Int

    func location(in text: NSString) -> Int {
        NativeEditorSelectionEngine.location(line: line - 1, column: column - 1, in: text)
    }
}

struct HandoffWorkspaceAnchor: Codable, Equatable {
    let primary: String
    let additionalRoots: [HandoffMountedRoot]

    init(primary: String, additionalRoots: [HandoffMountedRoot] = []) {
        self.primary = (primary as NSString).standardizingPath
        self.additionalRoots = additionalRoots
    }

    init(workspace: Workspace) {
        self.init(
            primary: workspace.primary.path,
            additionalRoots: workspace.additionalRoots.map(HandoffMountedRoot.init(root:))
        )
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case primary, additionalRoots }
}

struct HandoffMountedRoot: Codable, Equatable {
    let path: String
    let mountMode: String

    init(path: String, mountMode: String = MountMode.extend.rawValue) {
        self.path = (path as NSString).standardizingPath
        self.mountMode = mountMode
    }

    init(root: MountedRoot) {
        self.init(path: root.path, mountMode: root.mountMode.rawValue)
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case path, mountMode }
}

struct HandoffEvidenceRef: Codable, Equatable {
    let kind: String
    let label: String
    let path: String?
    let entryID: String?

    init(kind: String, label: String, path: String? = nil, entryID: String? = nil) {
        self.kind = kind
        self.label = label
        self.path = path
        self.entryID = entryID
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case kind, label, path, entryID }

    var agentEvidenceRef: AgentHandoffEvidenceRef {
        AgentHandoffEvidenceRef(
            kind: kind,
            label: label,
            path: path,
            uri: entryID
        )
    }
}

enum HandoffEnvelopeURLCodecError: LocalizedError, Equatable {
    case invalidURL
    case missingEnvelope
    case invalidBase64
    case invalidKind(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "The handoff URL could not be created.")
        case .missingEnvelope:
            return String(localized: "The handoff URL is missing its envelope query parameter.")
        case .invalidBase64:
            return String(localized: "The handoff envelope is not valid base64 JSON.")
        case .invalidKind(let kind):
            return String(localized: "Unsupported handoff envelope kind: \(kind).")
        }
    }
}

enum HandoffEnvelopeSerializationError: LocalizedError, Equatable {
    case invalidJSON

    var errorDescription: String? {
        switch self {
        case .invalidJSON:
            return String(localized: "The handoff envelope could not be converted to JSON.")
        }
    }
}

private extension Data {
    init?(base64URLEncoded rawValue: String) {
        var value = rawValue
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = value.count % 4
        if padding > 0 {
            value.append(String(repeating: "=", count: 4 - padding))
        }
        self.init(base64Encoded: value)
    }
}
