//
//  HarnSessionRegistry.swift
//  BurinCore
//
//  Process-wide registry of in-scope Harn sessions — coding-agent loops,
//  notebook cells, debug launches. The registry is what the IDE's Sessions
//  pane renders; it is coding-agent aware (stores the pipeline / task /
//  transcript snapshot), which is why it lives in burin-code and not in
//  ~/projects/harn.
//
//  Cross-platform: avoids Apple-only APIs so the Linux CI target builds.
//

import Foundation

#if canImport(Combine)
import Combine
#endif

/// Kind of Harn run registered with the IDE.
public enum HarnSessionKind: String, Codable, Sendable {
    case agentLoop
    case notebookCell
    case debugLaunch
}

/// Lifecycle state of a registered Harn session.
public enum HarnSessionState: String, Codable, Sendable {
    case starting
    case running
    case paused
    case finished
    /// The person stopped it. Not a failure, and not work that finished.
    case stopped
    case failed
}

/// Minimum metadata the Sessions pane needs to render a foldable panel.
public struct HarnSessionEntry: Identifiable, Sendable {
    public let id: UUID
    public var kind: HarnSessionKind
    public var label: String
    public var projectRoot: String
    public var pipelinePath: String?
    public var task: String
    public var model: String?
    public var provider: String?
    public var startedAt: Date
    public var endedAt: Date?
    public var state: HarnSessionState
    public var runRecordPath: String?
    public var parentId: String?
    public var childIds: [String]
    public var branchedAtEventIndex: Int?
    /// Latest live transcript/message snapshot, if the source can stream it.
    public var transcriptSnapshot: [[String: String]]
    /// What the user was told when the session failed, so the Sessions
    /// pane's failure marker can explain itself.
    public var failureReason: String?
    /// The user has seen and dismissed the failure; the pane stops
    /// highlighting it.
    public var failureAcknowledged = false

    /// A row title for a session started from `task`: its first non-empty
    /// line with whitespace collapsed, cut at a word boundary. The workspace
    /// name is not part of it; every row in a window shares the workspace.
    public static func title(forTask task: String, fallback: String, maxLength: Int = 80) -> String {
        let firstLine = task
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .first { !$0.isEmpty }
        guard let line = firstLine else { return fallback }
        guard line.count > maxLength else { return line }
        let cut = line.prefix(maxLength)
        var wordEnd = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        while let last = wordEnd.last, last.isPunctuation || last.isWhitespace {
            wordEnd = wordEnd.dropLast()
        }
        return String(wordEnd) + "…"
    }

    public init(
        id: UUID = UUID(),
        kind: HarnSessionKind,
        label: String,
        projectRoot: String,
        pipelinePath: String? = nil,
        task: String = "",
        model: String? = nil,
        provider: String? = nil,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        state: HarnSessionState = .starting,
        runRecordPath: String? = nil,
        parentId: String? = nil,
        childIds: [String] = [],
        branchedAtEventIndex: Int? = nil,
        transcriptSnapshot: [[String: String]] = [],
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
        self.runRecordPath = runRecordPath
        self.parentId = parentId
        self.childIds = childIds
        self.branchedAtEventIndex = branchedAtEventIndex
        self.transcriptSnapshot = transcriptSnapshot
        self.failureReason = failureReason
        self.failureAcknowledged = failureAcknowledged
    }
}

private enum HarnSessionRegistryMutations {
    static func liveCount(in entries: [HarnSessionEntry]) -> Int {
        entries.filter { $0.state == .running || $0.state == .paused || $0.state == .starting }.count
    }

    static func register(_ entry: HarnSessionEntry, in entries: inout [HarnSessionEntry]) {
        entries.insert(entry, at: 0)
        if let parentId = entry.parentId {
            link(parentId: parentId, childId: entry.id.uuidString, in: &entries)
        }
    }

    static func updateState(
        id: UUID,
        state: HarnSessionState,
        failureReason: String?,
        in entries: inout [HarnSessionEntry]
    ) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].state = state
        entries[idx].failureReason = state == .failed ? failureReason : nil
        entries[idx].failureAcknowledged = false
        if state == .finished || state == .stopped || state == .failed {
            entries[idx].endedAt = Date()
        }
    }

    static func acknowledgeFailure(id: UUID, in entries: inout [HarnSessionEntry]) {
        guard let idx = entries.firstIndex(where: { $0.id == id }), entries[idx].state == .failed else { return }
        entries[idx].failureAcknowledged = true
    }

    static func attachRunRecord(id: UUID, path: String, in entries: inout [HarnSessionEntry]) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].runRecordPath = path
    }

    static func appendTranscript(id: UUID, message: [String: String], in entries: inout [HarnSessionEntry]) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].transcriptSnapshot.append(message)
    }

    static func link(parentId: String, childId: String, in entries: inout [HarnSessionEntry]) {
        guard let idx = entries.firstIndex(where: { $0.id.uuidString == parentId }) else { return }
        if !entries[idx].childIds.contains(childId) {
            entries[idx].childIds.append(childId)
        }
    }

    static func terminateAll(in entries: inout [HarnSessionEntry]) {
        for idx in entries.indices where entries[idx].state == .running || entries[idx].state == .paused {
            entries[idx].state = .finished
            entries[idx].endedAt = Date()
        }
    }
}

/// Process-wide registry of in-scope Harn runs. Uses `ObservableObject`
/// on platforms where Combine is available so SwiftUI can observe live
/// changes; uses the same in-memory model behind a lock elsewhere.
#if canImport(Combine)
@MainActor
public final class HarnSessionRegistry: ObservableObject {
    public static let shared = HarnSessionRegistry()

    @Published public private(set) var entries: [HarnSessionEntry] = []

    public var liveCount: Int { HarnSessionRegistryMutations.liveCount(in: entries) }

    /// Optional write-through cache that mirrors the in-memory entries to
    /// disk so the IDE can render "N agents running" instantly on launch
    /// before the live attach completes. The cache is best-effort — the
    /// external `harn serve api`'s own `/v1/sessions` listing remains the
    /// source of truth for cross-launch state.
    public var persistentCache: PersistentSessionRegistry? {
        didSet { persist() }
    }

    /// Anchor metadata describing where a registered session lives in the
    /// external runtime. Keyed by the in-memory UUID. Empty for sessions
    /// driven by the in-process bridge.
    private struct ExternalAnchor {
        let sessionID: String
        let baseURL: String?
    }
    private var externalAnchors: [UUID: ExternalAnchor] = [:]

    init() {}

    /// Restore entries persisted by a previous IDE launch. Idempotent — a
    /// second call after live attach has populated the registry is a no-op
    /// for entries already present.
    public func rehydrate(from snapshot: PersistentSessionSnapshot) {
        for record in snapshot.records {
            guard let entry = HarnSessionEntry.from(persistent: record),
                  !entries.contains(where: { $0.id == entry.id })
            else { continue }
            entries.append(entry)
            if let externalID = record.externalSessionID {
                externalAnchors[entry.id] = ExternalAnchor(
                    sessionID: externalID,
                    baseURL: record.externalRuntimeBaseURL
                )
            }
        }
    }

    public func register(_ entry: HarnSessionEntry) {
        HarnSessionRegistryMutations.register(entry, in: &entries)
        persist()
    }

    public func register(
        _ entry: HarnSessionEntry,
        externalSessionID: String?,
        externalRuntimeBaseURL: String?
    ) {
        HarnSessionRegistryMutations.register(entry, in: &entries)
        if let externalSessionID {
            externalAnchors[entry.id] = ExternalAnchor(
                sessionID: externalSessionID,
                baseURL: externalRuntimeBaseURL
            )
        }
        persist()
    }

    /// - Parameter failureReason: what the user was told, for `.failed`.
    public func updateState(id: UUID, state: HarnSessionState, failureReason: String? = nil) {
        HarnSessionRegistryMutations.updateState(id: id, state: state, failureReason: failureReason, in: &entries)
        persist()
    }

    public func acknowledgeFailure(id: UUID) {
        HarnSessionRegistryMutations.acknowledgeFailure(id: id, in: &entries)
        persist()
    }

    public func attachRunRecord(id: UUID, path: String) {
        HarnSessionRegistryMutations.attachRunRecord(id: id, path: path, in: &entries)
        persist()
    }

    public func appendTranscript(id: UUID, message: [String: String]) {
        HarnSessionRegistryMutations.appendTranscript(id: id, message: message, in: &entries)
        // Transcript append fires per token — debounce the disk write by
        // *not* persisting here. The next state change will flush it.
    }

    public func link(parentId: String, childId: String) {
        HarnSessionRegistryMutations.link(parentId: parentId, childId: childId, in: &entries)
        persist()
    }

    public func remove(id: UUID) {
        entries.removeAll { $0.id == id }
        externalAnchors.removeValue(forKey: id)
        persist()
    }

    public func entry(id: UUID) -> HarnSessionEntry? {
        entries.first { $0.id == id }
    }

    public func externalSessionID(for id: UUID) -> String? {
        externalAnchors[id]?.sessionID
    }

    /// Terminate any running entries (best-effort — the caller still has to
    /// kill the underlying subprocess). Used by `applicationWillTerminate`
    /// when the IDE is operating in `inProcess` runtime mode.
    public func terminateAll() {
        HarnSessionRegistryMutations.terminateAll(in: &entries)
        persist()
    }

    /// Detach the IDE from any externally-owned sessions without touching
    /// their lifecycle. Used by `applicationWillTerminate` in
    /// `externalServe` mode so the supervised `harn serve api` keeps
    /// running and the long-running session keeps making progress while
    /// the IDE is closed.
    ///
    /// Marks each anchored entry as `paused` from the IDE's perspective so
    /// the live-count badge stops counting it as "running here"; the
    /// external server's `/v1/sessions` listing remains authoritative on
    /// re-launch and will flip the state back to `running` if the work is
    /// still in-flight.
    public func detachAllExternal() {
        for idx in entries.indices where externalAnchors[entries[idx].id] != nil {
            if entries[idx].state == .running {
                entries[idx].state = .paused
            }
        }
        persist()
    }

    private func persist() {
        guard let cache = persistentCache else { return }
        let records = entries.map { entry in
            let anchor = externalAnchors[entry.id]
            return entry.toPersistentRecord(
                externalSessionID: anchor?.sessionID,
                externalRuntimeBaseURL: anchor?.baseURL
            )
        }
        cache.save(records)
    }
}
#else
public final class HarnSessionRegistry: @unchecked Sendable {
    public static let shared = HarnSessionRegistry()
    private struct State {
        var entries: [HarnSessionEntry] = []
        var externalAnchors: [UUID: (sessionID: String, baseURL: String?)] = [:]
    }
    private let stateBox = MutexBox<State>(initialState: State())
    private let cacheBox = MutexBox<PersistentSessionRegistry?>(initialState: nil)

    public var entries: [HarnSessionEntry] {
        stateBox.withLock { $0.entries }
    }

    public var liveCount: Int {
        stateBox.withLock { HarnSessionRegistryMutations.liveCount(in: $0.entries) }
    }

    public var persistentCache: PersistentSessionRegistry? {
        get { cacheBox.withLock { $0 } }
        set {
            cacheBox.withLock { $0 = newValue }
            persist()
        }
    }

    init() {}

    public func rehydrate(from snapshot: PersistentSessionSnapshot) {
        stateBox.withLock { state in
            for record in snapshot.records {
                guard let entry = HarnSessionEntry.from(persistent: record),
                      !state.entries.contains(where: { $0.id == entry.id })
                else { continue }
                state.entries.append(entry)
                if let externalID = record.externalSessionID {
                    state.externalAnchors[entry.id] = (externalID, record.externalRuntimeBaseURL)
                }
            }
        }
    }

    public func register(_ entry: HarnSessionEntry) {
        stateBox.withLock { HarnSessionRegistryMutations.register(entry, in: &$0.entries) }
        persist()
    }

    public func register(
        _ entry: HarnSessionEntry,
        externalSessionID: String?,
        externalRuntimeBaseURL: String?
    ) {
        stateBox.withLock { state in
            HarnSessionRegistryMutations.register(entry, in: &state.entries)
            if let externalSessionID {
                state.externalAnchors[entry.id] = (externalSessionID, externalRuntimeBaseURL)
            }
        }
        persist()
    }

    public func updateState(id: UUID, state: HarnSessionState, failureReason: String? = nil) {
        stateBox.withLock {
            HarnSessionRegistryMutations.updateState(id: id, state: state, failureReason: failureReason, in: &$0.entries)
        }
        persist()
    }

    public func acknowledgeFailure(id: UUID) {
        stateBox.withLock { HarnSessionRegistryMutations.acknowledgeFailure(id: id, in: &$0.entries) }
        persist()
    }

    public func attachRunRecord(id: UUID, path: String) {
        stateBox.withLock { HarnSessionRegistryMutations.attachRunRecord(id: id, path: path, in: &$0.entries) }
        persist()
    }

    public func appendTranscript(id: UUID, message: [String: String]) {
        stateBox.withLock { HarnSessionRegistryMutations.appendTranscript(id: id, message: message, in: &$0.entries) }
        // See Combine variant: deliberately skip disk flush on transcript
        // append; the next state change covers it.
    }

    public func link(parentId: String, childId: String) {
        stateBox.withLock { HarnSessionRegistryMutations.link(parentId: parentId, childId: childId, in: &$0.entries) }
        persist()
    }

    public func remove(id: UUID) {
        stateBox.withLock {
            $0.entries.removeAll { $0.id == id }
            $0.externalAnchors.removeValue(forKey: id)
        }
        persist()
    }

    public func entry(id: UUID) -> HarnSessionEntry? {
        stateBox.withLock { $0.entries.first { $0.id == id } }
    }

    public func externalSessionID(for id: UUID) -> String? {
        stateBox.withLock { $0.externalAnchors[id]?.sessionID }
    }

    public func terminateAll() {
        stateBox.withLock { HarnSessionRegistryMutations.terminateAll(in: &$0.entries) }
        persist()
    }

    public func detachAllExternal() {
        stateBox.withLock { state in
            for idx in state.entries.indices where state.externalAnchors[state.entries[idx].id] != nil {
                if state.entries[idx].state == .running {
                    state.entries[idx].state = .paused
                }
            }
        }
        persist()
    }

    private func persist() {
        guard let cache = cacheBox.withLock({ $0 }) else { return }
        let records = stateBox.withLock { state -> [PersistentSessionRecord] in
            state.entries.map { entry in
                let anchor = state.externalAnchors[entry.id]
                return entry.toPersistentRecord(
                    externalSessionID: anchor?.sessionID,
                    externalRuntimeBaseURL: anchor?.baseURL
                )
            }
        }
        cache.save(records)
    }
}
#endif

public enum HarnSessionRegistryAccess {
    public static func register(_ entry: HarnSessionEntry) async {
        #if canImport(Combine)
        await MainActor.run {
            HarnSessionRegistry.shared.register(entry)
        }
        #else
        HarnSessionRegistry.shared.register(entry)
        #endif
    }

    public static func register(
        _ entry: HarnSessionEntry,
        externalSessionID: String?,
        externalRuntimeBaseURL: String?
    ) async {
        #if canImport(Combine)
        await MainActor.run {
            HarnSessionRegistry.shared.register(
                entry,
                externalSessionID: externalSessionID,
                externalRuntimeBaseURL: externalRuntimeBaseURL
            )
        }
        #else
        HarnSessionRegistry.shared.register(
            entry,
            externalSessionID: externalSessionID,
            externalRuntimeBaseURL: externalRuntimeBaseURL
        )
        #endif
    }

    public static func detachAllExternal() async {
        #if canImport(Combine)
        await MainActor.run {
            HarnSessionRegistry.shared.detachAllExternal()
        }
        #else
        HarnSessionRegistry.shared.detachAllExternal()
        #endif
    }

    public static func rehydrate(from snapshot: PersistentSessionSnapshot) async {
        #if canImport(Combine)
        await MainActor.run {
            HarnSessionRegistry.shared.rehydrate(from: snapshot)
        }
        #else
        HarnSessionRegistry.shared.rehydrate(from: snapshot)
        #endif
    }

    public static func install(persistentCache: PersistentSessionRegistry) async {
        #if canImport(Combine)
        await MainActor.run {
            HarnSessionRegistry.shared.persistentCache = persistentCache
        }
        #else
        HarnSessionRegistry.shared.persistentCache = persistentCache
        #endif
    }

    public static func updateState(id: UUID, state: HarnSessionState, failureReason: String? = nil) async {
        #if canImport(Combine)
        await MainActor.run {
            HarnSessionRegistry.shared.updateState(id: id, state: state, failureReason: failureReason)
        }
        #else
        HarnSessionRegistry.shared.updateState(id: id, state: state, failureReason: failureReason)
        #endif
    }

    public static func appendTranscript(id: UUID, message: [String: String]) async {
        #if canImport(Combine)
        await MainActor.run {
            HarnSessionRegistry.shared.appendTranscript(id: id, message: message)
        }
        #else
        HarnSessionRegistry.shared.appendTranscript(id: id, message: message)
        #endif
    }

    public static func enqueueTranscriptAppend(id: UUID, message: [String: String]) {
        #if canImport(Combine)
        Task { @MainActor in
            HarnSessionRegistry.shared.appendTranscript(id: id, message: message)
        }
        #else
        HarnSessionRegistry.shared.appendTranscript(id: id, message: message)
        #endif
    }

    public static func remove(id: UUID) async {
        #if canImport(Combine)
        await MainActor.run {
            HarnSessionRegistry.shared.remove(id: id)
        }
        #else
        HarnSessionRegistry.shared.remove(id: id)
        #endif
    }

    public static func entry(id: UUID) async -> HarnSessionEntry? {
        #if canImport(Combine)
        await MainActor.run {
            HarnSessionRegistry.shared.entry(id: id)
        }
        #else
        HarnSessionRegistry.shared.entry(id: id)
        #endif
    }
}
