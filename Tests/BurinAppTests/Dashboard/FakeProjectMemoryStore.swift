import Foundation
@testable import BurinCore

/// In-memory stand-in for the `knowledge/memory` pipeline. Like the pipeline,
/// adding a rule the store already holds returns that memory as deduplicated.
actor FakeProjectMemoryStore: ProjectMemoryStoring {
    struct Added: Sendable {
        let text: String
        let status: AgentMemoryStatus
        let source: String?
        let confidence: AgentMemoryConfidence?
    }

    private(set) var added: [Added] = []
    /// Ids actually deleted; forgetting one already gone succeeds and records nothing.
    private(set) var forgotten: [String] = []
    private var live: [String: (text: String, status: AgentMemoryStatus)] = [:]
    private var addFailure: ProjectMemoryError?
    private var duringNextAdd: (@Sendable () async -> Void)?

    func failNextAdd(with error: ProjectMemoryError) { addFailure = error }

    /// Runs while the next add is in flight, before it returns.
    func duringNextAdd(_ action: @escaping @Sendable () async -> Void) { duringNextAdd = action }

    /// A memory the user saved by hand, outside any bulletin.
    func seed(id: String, text: String, status: AgentMemoryStatus) { live[id] = (text, status) }

    func status(of id: String) -> AgentMemoryStatus? { live[id]?.status }

    func list() async throws -> ProjectMemoryListing { ProjectMemoryListing(memories: []) }

    func add(
        text: String,
        scope: AgentMemoryScope,
        status: AgentMemoryStatus,
        pinned: Bool,
        fields: ProjectMemoryFields
    ) async throws -> ProjectMemoryAddResult {
        if let failure = addFailure {
            addFailure = nil
            throw failure
        }
        if let action = duringNextAdd {
            duringNextAdd = nil
            await action()
        }
        if let (id, existing) = live.first(where: { $0.value.text.lowercased() == text.lowercased() }) {
            return ProjectMemoryAddResult(
                memory: try memory(id: id, scope: scope, text: existing.text, status: existing.status),
                deduplicated: true
            )
        }
        added.append(Added(text: text, status: status, source: fields.source, confidence: fields.confidence))
        let id = "memory-\(added.count)"
        live[id] = (text, status)
        return ProjectMemoryAddResult(
            memory: try memory(id: id, scope: scope, text: text, status: status),
            deduplicated: false
        )
    }

    func forget(id: String, scope: AgentMemoryScope) async throws {
        if live.removeValue(forKey: id) != nil { forgotten.append(id) }
    }

    func setStatus(id: String, scope: AgentMemoryScope, status: AgentMemoryStatus) async throws -> ProjectMemory {
        guard let existing = live[id] else { throw ProjectMemoryError.notFound(id) }
        live[id] = (existing.text, status)
        return try memory(id: id, scope: scope, text: existing.text, status: status)
    }

    private func memory(id: String, scope: AgentMemoryScope, text: String, status: AgentMemoryStatus) throws
        -> ProjectMemory {
        let json = try JSONSerialization.data(withJSONObject: [
            "id": id, "scope": scope.rawValue, "text": text, "status": status.rawValue
        ])
        return try JSONDecoder().decode(ProjectMemory.self, from: json)
    }
}
