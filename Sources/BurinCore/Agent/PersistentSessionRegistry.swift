//
//  PersistentSessionRegistry.swift
//  BurinCore
//
//  Disk-backed snapshot of `HarnSessionRegistry`. The in-memory registry
//  is the authoritative view of *live* sessions; this snapshot lets the
//  IDE render "N agents running" instantly on launch — before the live
//  HTTP attach to `harn serve api` completes — and lets us surface
//  sessions the user kicked off in a previous launch that are still
//  running outside the IDE.
//
//  The source of truth across launches remains the external server's own
//  `/v1/sessions` listing; this cache is best-effort and is reconciled
//  against the server on every successful attach.
//

import Foundation

public struct PersistentSessionRecord: Codable, Sendable, Equatable {
    public let id: String
    public let kind: String
    public let label: String
    public let projectRoot: String
    public let pipelinePath: String?
    public let task: String
    public let model: String?
    public let provider: String?
    public let startedAt: Date
    public let endedAt: Date?
    public let state: String
    public let failureReason: String?
    public let failureAcknowledged: Bool
    public let runRecordPath: String?
    public let parentID: String?
    public let childIDs: [String]
    public let branchedAtEventIndex: Int?
    /// Optional anchor to the external runtime that owns this session.
    /// Lets re-launching clients reconnect even when the IDE has lost its
    /// in-memory registry. nil for in-process bridges.
    public let externalSessionID: String?
    public let externalRuntimeBaseURL: String?

    public init(
        id: String,
        kind: String,
        label: String,
        projectRoot: String,
        pipelinePath: String? = nil,
        task: String = "",
        model: String? = nil,
        provider: String? = nil,
        startedAt: Date,
        endedAt: Date? = nil,
        state: String,
        runRecordPath: String? = nil,
        parentID: String? = nil,
        childIDs: [String] = [],
        branchedAtEventIndex: Int? = nil,
        externalSessionID: String? = nil,
        externalRuntimeBaseURL: String? = nil,
        failureReason: String? = nil,
        failureAcknowledged: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.projectRoot = projectRoot
        self.pipelinePath = pipelinePath
        self.task = task
        self.model = model
        self.provider = provider
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.state = state
        self.failureReason = failureReason
        self.failureAcknowledged = failureAcknowledged
        self.runRecordPath = runRecordPath
        self.parentID = parentID
        self.childIDs = childIDs
        self.branchedAtEventIndex = branchedAtEventIndex
        self.externalSessionID = externalSessionID
        self.externalRuntimeBaseURL = externalRuntimeBaseURL
    }

    public var isLive: Bool {
        state == "running" || state == "paused" || state == "starting"
    }
}

public struct PersistentSessionSnapshot: Codable, Sendable, Equatable {
    public let updatedAt: Date
    public let records: [PersistentSessionRecord]

    public init(updatedAt: Date, records: [PersistentSessionRecord]) {
        self.updatedAt = updatedAt
        self.records = records
    }

    public var liveCount: Int {
        records.filter(\.isLive).count
    }
}

public final class PersistentSessionRegistry: @unchecked Sendable {
    private let storeURL: URL
    private let now: () -> Date
    private let writeQueue = DispatchQueue(label: "com.burin.persistent-session-registry")

    public init(storeURL: URL? = nil, now: @escaping () -> Date = { Date() }) {
        self.storeURL = storeURL ?? Self.defaultStoreURL()
        self.now = now
    }

    public static func defaultStoreURL() -> URL {
        URL(fileURLWithPath: BurinPlatformPaths.burinFile("sessions/registry.json"))
    }

    /// Read the cache. Returns an empty snapshot if the file is missing
    /// or corrupt — never throws, because a missing cache is the steady
    /// state for first launches.
    public func load() -> PersistentSessionSnapshot {
        guard FileManager.default.fileExists(atPath: storeURL.path),
              let data = try? Data(contentsOf: storeURL),
              let snapshot = try? Self.decoder.decode(PersistentSessionSnapshot.self, from: data)
        else {
            return PersistentSessionSnapshot(updatedAt: now(), records: [])
        }
        return snapshot
    }

    /// Persist `records` atomically. Schedules a write on a background
    /// queue so callers (often on `@MainActor`) don't block on disk I/O.
    public func save(_ records: [PersistentSessionRecord]) {
        let snapshot = PersistentSessionSnapshot(updatedAt: now(), records: records)
        writeQueue.async { [storeURL] in
            try? Self.ensureDirectoryExists(for: storeURL)
            guard let data = try? Self.encoder.encode(snapshot) else { return }
            // `Data.write(options: .atomic)` writes to a temp file then
            // renames, so concurrent readers always see a coherent file.
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    /// Synchronous variant for tests and shutdown-time flushes where we
    /// must observe the write before returning.
    public func saveSync(_ records: [PersistentSessionRecord]) throws {
        let snapshot = PersistentSessionSnapshot(updatedAt: now(), records: records)
        try Self.ensureDirectoryExists(for: storeURL)
        let data = try Self.encoder.encode(snapshot)
        try data.write(to: storeURL, options: .atomic)
    }

    /// Block until any pending background writes have drained. Called
    /// from `applicationWillTerminate` so a session-state mutation made
    /// moments before quit cannot be lost to the process exit.
    public func flush(timeout: TimeInterval = 1.0) {
        let semaphore = DispatchSemaphore(value: 0)
        writeQueue.async { semaphore.signal() }
        _ = semaphore.wait(timeout: .now() + timeout)
    }

    /// Remove the on-disk cache; used by tests and by the
    /// settings "Reset external runtime" action.
    public func clear() {
        try? FileManager.default.removeItem(at: storeURL)
    }

    public var storePath: String { storeURL.path }

    // MARK: - Codec

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static func ensureDirectoryExists(for url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }
}

// MARK: - Bridge to in-memory registry

extension HarnSessionEntry {
    public func toPersistentRecord(
        externalSessionID: String? = nil,
        externalRuntimeBaseURL: String? = nil
    ) -> PersistentSessionRecord {
        PersistentSessionRecord(
            id: id.uuidString,
            kind: kind.rawValue,
            label: label,
            projectRoot: projectRoot,
            pipelinePath: pipelinePath,
            task: task,
            model: model,
            provider: provider,
            startedAt: startedAt,
            endedAt: endedAt,
            state: state.rawValue,
            runRecordPath: runRecordPath,
            parentID: parentId,
            childIDs: childIds,
            branchedAtEventIndex: branchedAtEventIndex,
            externalSessionID: externalSessionID,
            externalRuntimeBaseURL: externalRuntimeBaseURL,
            failureReason: failureReason,
            failureAcknowledged: failureAcknowledged
        )
    }

    public static func from(persistent record: PersistentSessionRecord) -> HarnSessionEntry? {
        guard let uuid = UUID(uuidString: record.id),
              let kind = HarnSessionKind(rawValue: record.kind),
              let state = HarnSessionState(rawValue: record.state)
        else { return nil }
        return HarnSessionEntry(
            id: uuid,
            kind: kind,
            label: record.label,
            projectRoot: record.projectRoot,
            pipelinePath: record.pipelinePath,
            task: record.task,
            model: record.model,
            provider: record.provider,
            startedAt: record.startedAt,
            endedAt: record.endedAt,
            state: state,
            runRecordPath: record.runRecordPath,
            parentId: record.parentID,
            childIds: record.childIDs,
            branchedAtEventIndex: record.branchedAtEventIndex,
            failureReason: record.failureReason,
            failureAcknowledged: record.failureAcknowledged
        )
    }
}
