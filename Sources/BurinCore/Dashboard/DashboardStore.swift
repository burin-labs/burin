import Foundation

public enum DashboardStoreDiagnostic: Equatable, Sendable {
    case corruptSnapshot(path: String, message: String)
    case unknownSnapshotSchema(path: String, found: String)
    case unsupportedSnapshotVersion(path: String, found: Int, supported: Int)
    case eventLogUnreadable(path: String, message: String)
    case corruptEvent(path: String, line: Int, message: String)
    case unknownEventSchema(path: String, line: Int, found: String)
    case unsupportedEventVersion(path: String, line: Int, found: Int, supported: Int)
    case eventDocumentMismatch(line: Int, eventID: String, expected: String, found: String)
}

public struct DashboardStoreLoadResult: Equatable, Sendable {
    public var document: DashboardDocument?
    public var diagnostics: [DashboardStoreDiagnostic]

    public init(document: DashboardDocument?, diagnostics: [DashboardStoreDiagnostic] = []) {
        self.document = document
        self.diagnostics = diagnostics
    }
}

public enum DashboardStoreError: LocalizedError, Equatable {
    case emptyProjectRoot
    case documentMismatch(expected: String, found: String)
    case invalidWidgetID(String)
    case nonMonotonicSequence(event: Int, current: Int)
    case pathOutsideRoot(path: String, root: String)
    case persistFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyProjectRoot:
            return "Dashboard project root was empty."
        case .documentMismatch(let expected, let found):
            return "Dashboard event targets document '\(found)', but the current document is '\(expected)'."
        case .invalidWidgetID(let id):
            return "Dashboard widget id contains unsupported characters: '\(id)'."
        case .nonMonotonicSequence(let event, let current):
            return "Dashboard event sequence \(event) must be greater than current sequence \(current)."
        case .pathOutsideRoot(let path, let root):
            return "Dashboard path '\(path)' is outside project root '\(root)'."
        case .persistFailed(let detail):
            return "Could not persist dashboard state: \(detail)"
        }
    }
}

public final class DashboardStore: @unchecked Sendable {
    public static let directorySubpath = ".burin/home"
    public static let snapshotFileName = "dashboard.json"
    public static let eventLogFileName = "events.jsonl"

    private let projectRoot: URL
    private let fileManager: FileManager
    private let clock: @Sendable () -> Date
    private let idGenerator: @Sendable () -> String
    private let queue = DispatchQueue(label: "burin.dashboard.store")

    public init(
        projectRoot: String,
        fileManager: FileManager = .default,
        clock: @escaping @Sendable () -> Date = { Date() },
        idGenerator: @escaping @Sendable () -> String = { UUID().uuidString }
    ) throws {
        let root = try Self.normalizedProjectRoot(projectRoot)
        let home = root.appendingPathComponent(Self.directorySubpath, isDirectory: true)
        guard PathScope.contains(path: home.path, in: root.path) else {
            throw DashboardStoreError.pathOutsideRoot(path: home.path, root: root.path)
        }
        self.projectRoot = root
        self.fileManager = fileManager
        self.clock = clock
        self.idGenerator = idGenerator
    }

    public var dashboardURL: URL {
        homeDirectoryURL.appendingPathComponent(Self.snapshotFileName)
    }

    public var eventLogURL: URL {
        homeDirectoryURL.appendingPathComponent(Self.eventLogFileName)
    }

    public var widgetsDirectoryURL: URL {
        homeDirectoryURL.appendingPathComponent("widgets", isDirectory: true)
    }

    public func widgetManifestURL(widgetID: String) throws -> URL {
        guard widgetID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw DashboardStoreError.invalidWidgetID(widgetID)
        }
        let url = widgetsDirectoryURL
            .appendingPathComponent(widgetID, isDirectory: true)
            .appendingPathComponent("manifest.json")
        guard PathScope.contains(path: url.path, in: projectRoot.path) else {
            throw DashboardStoreError.pathOutsideRoot(path: url.path, root: projectRoot.path)
        }
        return url
    }

    public func load() -> DashboardStoreLoadResult {
        queue.sync { loadUnlocked() }
    }

    public func replay() -> DashboardStoreLoadResult {
        queue.sync { replayUnlocked() }
    }

    @discardableResult
    public func replaceDocument(
        _ document: DashboardDocument,
        actor: DashboardEventActor,
        occurredAt: Date? = nil,
        eventID: String? = nil
    ) throws -> DashboardDocument {
        try record(
            documentID: document.id,
            payload: .replaceDocument(document),
            actor: actor,
            occurredAt: occurredAt,
            eventID: eventID
        )
    }

    @discardableResult
    public func record(
        documentID: String,
        payload: DashboardEventPayload,
        actor: DashboardEventActor,
        occurredAt: Date? = nil,
        eventID: String? = nil
    ) throws -> DashboardDocument {
        try queue.sync {
            let current = loadUnlocked().document
            let event = DashboardEvent(
                id: eventID ?? idGenerator(),
                documentID: documentID,
                sequence: (current?.lastEventSequence ?? 0) + 1,
                occurredAt: occurredAt ?? clock(),
                actor: actor,
                payload: payload
            )
            return try applyUnlocked(event)
        }
    }

    @discardableResult
    public func apply(_ event: DashboardEvent) throws -> DashboardDocument {
        try queue.sync { try applyUnlocked(event) }
    }

    public func clear() throws {
        try queue.sync {
            if fileManager.fileExists(atPath: homeDirectoryURL.path) {
                try fileManager.removeItem(at: homeDirectoryURL)
            }
        }
    }

    private var homeDirectoryURL: URL {
        projectRoot.appendingPathComponent(Self.directorySubpath, isDirectory: true)
    }

    private func applyUnlocked(_ event: DashboardEvent) throws -> DashboardDocument {
        let current = loadUnlocked().document
        let currentSequence = current?.lastEventSequence ?? 0
        if let current, event.documentID != current.id {
            throw DashboardStoreError.documentMismatch(expected: current.id, found: event.documentID)
        }
        guard event.sequence > currentSequence else {
            throw DashboardStoreError.nonMonotonicSequence(
                event: event.sequence,
                current: currentSequence
            )
        }

        var document = current ?? DashboardDocument(
            id: event.documentID,
            createdAt: event.occurredAt,
            updatedAt: event.occurredAt
        )
        document.apply(event)
        try appendEventUnlocked(event)
        try writeSnapshotUnlocked(document)
        return document
    }

    private func loadUnlocked() -> DashboardStoreLoadResult {
        var diagnostics: [DashboardStoreDiagnostic] = []
        var document = readSnapshotUnlocked(diagnostics: &diagnostics)
        let eventRecords = readEventsUnlocked(diagnostics: &diagnostics)

        if document == nil {
            let replayed = replay(eventRecords: eventRecords, diagnostics: &diagnostics)
            document = replayed
        } else {
            applyTailEvents(eventRecords, to: &document, diagnostics: &diagnostics)
        }

        return DashboardStoreLoadResult(document: document, diagnostics: diagnostics)
    }

    private func replayUnlocked() -> DashboardStoreLoadResult {
        var diagnostics: [DashboardStoreDiagnostic] = []
        let eventRecords = readEventsUnlocked(diagnostics: &diagnostics)
        let document = replay(eventRecords: eventRecords, diagnostics: &diagnostics)
        return DashboardStoreLoadResult(document: document, diagnostics: diagnostics)
    }

    private func readSnapshotUnlocked(
        diagnostics: inout [DashboardStoreDiagnostic]
    ) -> DashboardDocument? {
        guard fileManager.fileExists(atPath: dashboardURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: dashboardURL)
            let header = try decoder.decode(DashboardRecordHeader.self, from: data)
            guard header.schema == DashboardDocument.schemaIdentifier else {
                diagnostics.append(.unknownSnapshotSchema(path: dashboardURL.path, found: header.schema))
                return nil
            }
            guard header.schemaVersion <= DashboardDocument.supportedSchemaVersion else {
                diagnostics.append(.unsupportedSnapshotVersion(
                    path: dashboardURL.path,
                    found: header.schemaVersion,
                    supported: DashboardDocument.supportedSchemaVersion
                ))
                return nil
            }
            return try decoder.decode(DashboardDocument.self, from: data)
        } catch {
            diagnostics.append(.corruptSnapshot(
                path: dashboardURL.path,
                message: String(describing: error)
            ))
            return nil
        }
    }

    private func readEventsUnlocked(
        diagnostics: inout [DashboardStoreDiagnostic]
    ) -> [DashboardEventRecord] {
        guard fileManager.fileExists(atPath: eventLogURL.path) else {
            return []
        }

        let body: String
        do {
            body = try String(contentsOf: eventLogURL, encoding: .utf8)
        } catch {
            diagnostics.append(.eventLogUnreadable(
                path: eventLogURL.path,
                message: String(describing: error)
            ))
            return []
        }

        var eventRecords: [DashboardEventRecord] = []
        for (offset, rawLine) in body.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = offset + 1
            guard !rawLine.isEmpty else { continue }
            guard let data = String(rawLine).data(using: .utf8) else {
                diagnostics.append(.corruptEvent(
                    path: eventLogURL.path,
                    line: line,
                    message: "Line was not valid UTF-8."
                ))
                continue
            }

            do {
                let header = try decoder.decode(DashboardRecordHeader.self, from: data)
                guard header.schema == DashboardEvent.schemaIdentifier else {
                    diagnostics.append(.unknownEventSchema(
                        path: eventLogURL.path,
                        line: line,
                        found: header.schema
                    ))
                    continue
                }
                guard header.schemaVersion <= DashboardEvent.supportedSchemaVersion else {
                    diagnostics.append(.unsupportedEventVersion(
                        path: eventLogURL.path,
                        line: line,
                        found: header.schemaVersion,
                        supported: DashboardEvent.supportedSchemaVersion
                    ))
                    continue
                }
                let event = try decoder.decode(DashboardEvent.self, from: data)
                eventRecords.append(DashboardEventRecord(line: line, event: event))
            } catch {
                diagnostics.append(.corruptEvent(
                    path: eventLogURL.path,
                    line: line,
                    message: String(describing: error)
                ))
            }
        }
        return eventRecords
    }

    private func replay(
        eventRecords: [DashboardEventRecord],
        diagnostics: inout [DashboardStoreDiagnostic]
    ) -> DashboardDocument? {
        var document: DashboardDocument?
        applyEvents(eventRecords, to: &document, diagnostics: &diagnostics, skipAppliedEvents: false)
        return document
    }

    private func applyTailEvents(
        _ eventRecords: [DashboardEventRecord],
        to document: inout DashboardDocument?,
        diagnostics: inout [DashboardStoreDiagnostic]
    ) {
        applyEvents(eventRecords, to: &document, diagnostics: &diagnostics, skipAppliedEvents: true)
    }

    private func applyEvents(
        _ eventRecords: [DashboardEventRecord],
        to document: inout DashboardDocument?,
        diagnostics: inout [DashboardStoreDiagnostic],
        skipAppliedEvents: Bool
    ) {
        for record in eventRecords {
            let event = record.event
            if let current = document {
                if skipAppliedEvents && event.sequence <= current.lastEventSequence {
                    continue
                }
                if event.documentID != current.id {
                    diagnostics.append(.eventDocumentMismatch(
                        line: record.line,
                        eventID: event.id,
                        expected: current.id,
                        found: event.documentID
                    ))
                    continue
                }
            }

            if document == nil {
                document = DashboardDocument(
                    id: event.documentID,
                    createdAt: event.occurredAt,
                    updatedAt: event.occurredAt
                )
            }
            document?.apply(event)
        }
    }

    private func appendEventUnlocked(_ event: DashboardEvent) throws {
        try ensureHomeDirectory()
        do {
            let data = try eventEncoder.encode(event)
            if !fileManager.fileExists(atPath: eventLogURL.path) {
                _ = fileManager.createFile(atPath: eventLogURL.path, contents: nil)
            }
            guard let handle = FileHandle(forWritingAtPath: eventLogURL.path) else {
                throw DashboardStoreError.persistFailed("Could not open event log for writing.")
            }
            defer { handle.closeFile() }
            handle.seekToEndOfFile()
            handle.write(data)
            handle.write(Data([0x0A]))
        } catch let error as DashboardStoreError {
            throw error
        } catch {
            throw DashboardStoreError.persistFailed(String(describing: error))
        }
    }

    private func writeSnapshotUnlocked(_ document: DashboardDocument) throws {
        try ensureHomeDirectory()
        do {
            let data = try snapshotEncoder.encode(document)
            try data.write(to: dashboardURL, options: .atomic)
        } catch {
            throw DashboardStoreError.persistFailed(String(describing: error))
        }
    }

    private func ensureHomeDirectory() throws {
        do {
            try fileManager.createDirectory(at: homeDirectoryURL, withIntermediateDirectories: true)
        } catch {
            throw DashboardStoreError.persistFailed(String(describing: error))
        }
    }

    private static func normalizedProjectRoot(_ rawRoot: String) throws -> URL {
        let trimmed = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "." else {
            throw DashboardStoreError.emptyProjectRoot
        }
        return URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
    }

    private var snapshotEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private var eventEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private struct DashboardRecordHeader: Decodable {
    let schema: String
    let schemaVersion: Int

    private enum CodingKeys: String, SnakeCaseCodingKey { case schema, schemaVersion }
}

private struct DashboardEventRecord {
    let line: Int
    let event: DashboardEvent
}
