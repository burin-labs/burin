//
//  PromptLibrarianWorkbenchModel.swift
//  burin
//
//  Native review model for prompt-librarian fragments. Harn owns hotspot
//  generation and prompt injection; this model only edits the per-repo catalog.
//

import Foundation
import BurinCore

enum PromptLibrarianWorkbenchItemKind: String {
    case pending
    case library
}

enum PromptLibrarianInjectionUserInfoKey {
    static let body = "body"
    static let fragmentID = "fragmentID"
}

@MainActor
final class PromptLibrarianWorkbenchModel: ObservableObject {
    let projectRoot: String

    @Published private(set) var library: [PromptLibrarianFragment] = []
    @Published private(set) var pending = PromptLibrarianPending()
    @Published private(set) var state = PromptLibrarianState()
    @Published private(set) var harvestedCount = 0
    @Published var selectedItemID: String?

    /// Optional registry override. Tests inject a fixture-pointed
    /// registry; production code lets `reload()` build the default
    /// five-lane App registry on demand.
    private let registryOverride: LibrarianRegistry?

    init(projectRoot: String, librarianRegistry: LibrarianRegistry? = nil) {
        self.projectRoot = projectRoot
        self.registryOverride = librarianRegistry
    }

    var pendingProposals: [PromptLibrarianFragment] {
        pending.proposals
    }

    var selectedKind: PromptLibrarianWorkbenchItemKind? {
        guard let selectedItemID else { return nil }
        return Self.kind(from: selectedItemID)
    }

    var selectedFragment: PromptLibrarianFragment? {
        guard let selectedItemID,
              let kind = Self.kind(from: selectedItemID),
              let fragmentID = Self.fragmentID(from: selectedItemID) else {
            return nil
        }
        switch kind {
        case .pending:
            return pending.proposals.first { $0.id == fragmentID }
        case .library:
            return library.first { $0.id == fragmentID }
        }
    }

    func reload() async throws {
        let store = try makeStore()
        let registry: LibrarianRegistry
        if let override = registryOverride {
            registry = override
        } else {
            registry = await LibrarianRegistryBuilder.makeAppRegistry()
        }
        // Route accepted-library reads through the prompts lane. Pending,
        // state, and harvested conversations stay on the concrete store
        // because they are review and telemetry state rather than prompt
        // records.
        let routedLibrary = await registry.query(
            LibrarianQuery(lane: .prompts, projectRoot: projectRoot)
        ).compactMap { record -> PromptLibrarianFragment? in
            if case let .prompt(value) = record { return value }
            return nil
        }
        library = routedLibrary
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        pending = store.loadPending()
        state = store.loadState()
        harvestedCount = store.loadHarvestedConversations().count

        if selectedFragment == nil {
            selectedItemID = pending.proposals.first.map { Self.itemID(kind: .pending, fragmentID: $0.id) }
                ?? library.first.map { Self.itemID(kind: .library, fragmentID: $0.id) }
        }
    }

    func accept(fragmentID: String) async throws {
        _ = try makeStore().acceptProposal(id: fragmentID)
        try await reload()
        selectedItemID = Self.itemID(kind: .library, fragmentID: fragmentID)
    }

    func reject(fragmentID: String) async throws {
        try makeStore().rejectProposal(id: fragmentID)
        try await reload()
    }

    func save(fragment: PromptLibrarianFragment, kind: PromptLibrarianWorkbenchItemKind) async throws {
        let store = try makeStore()
        switch kind {
        case .pending:
            var proposals = store.loadPending().proposals
            guard let index = proposals.firstIndex(where: { $0.id == fragment.id }) else {
                throw PromptLibrarianStoreError.proposalNotFound(fragment.id)
            }
            var edited = fragment
            edited.status = "pending_review"
            proposals[index] = edited
            try store.replacePending(proposals, generatedAt: pending.generatedAt)
        case .library:
            var fragments = store.loadLibrary()
            if let index = fragments.firstIndex(where: { $0.id == fragment.id }) {
                fragments[index] = fragment
            } else {
                fragments.append(fragment)
            }
            try store.saveLibrary(fragments)
        }
        try await reload()
        selectedItemID = Self.itemID(kind: kind, fragmentID: fragment.id)
    }

    func setOptedOut(fragmentID: String, optedOut: Bool) async throws {
        try makeStore().setOptedOut(fragmentID: fragmentID, optedOut: optedOut)
        try await reload()
        selectedItemID = Self.itemID(kind: .library, fragmentID: fragmentID)
    }

    func merge(proposalID: String, into targetID: String) async throws {
        let store = try makeStore()
        var library = store.loadLibrary()
        let proposals = store.loadPending().proposals
        guard let proposal = proposals.first(where: { $0.id == proposalID }) else {
            throw PromptLibrarianStoreError.proposalNotFound(proposalID)
        }
        guard let targetIndex = library.firstIndex(where: { $0.id == targetID }) else {
            throw PromptLibrarianStoreError.proposalNotFound(targetID)
        }

        library[targetIndex] = mergedFragment(target: library[targetIndex], proposal: proposal)
        try store.saveLibrary(library)
        try store.rejectProposal(id: proposalID)
        try await reload()
        selectedItemID = Self.itemID(kind: .library, fragmentID: targetID)
    }

    func isOptedOut(_ fragment: PromptLibrarianFragment) -> Bool {
        state.optedOut.contains(fragment.id)
    }

    func score(for fragment: PromptLibrarianFragment) -> PromptLibrarianFragmentScore? {
        state.utility[fragment.id]
    }

    func evidenceSummary(for fragment: PromptLibrarianFragment) -> String {
        var lines: [String] = []
        lines.append("Provenance: \(fragment.provenance)")
        lines.append("Support: \(supportCount(for: fragment)) conversation(s)")
        if let tokensSaved = fragment.tokensSaved {
            lines.append("Estimated token savings: \(tokensSaved)")
        }
        if let monthlySavingsUSD = fragment.monthlySavingsUSD {
            lines.append(String(format: "Estimated monthly savings: $%.4f", monthlySavingsUSD))
        }
        if let score = state.utility[fragment.id] {
            lines.append("Injected: \(score.injectionCount) time(s)")
            lines.append("Overrides: \(score.overrideCount)")
            lines.append(String(format: "Utility score: %.2f", score.score))
        }
        if let members = fragment.members, !members.isEmpty {
            lines.append("Source conversations: \(members.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }

    func injectionBlock(for fragment: PromptLibrarianFragment) -> String {
        """
        <prompt_librarian fragment_id="\(fragment.id)" provenance="\(fragment.provenance)">
        <provenance_chip>Injected from \(supportCount(for: fragment)) related past conversations</provenance_chip>
        \(fragment.body)
        </prompt_librarian>
        """
    }

    func supportCount(for fragment: PromptLibrarianFragment) -> Int {
        fragment.support ?? fragment.members?.count ?? 1
    }

    static func itemID(kind: PromptLibrarianWorkbenchItemKind, fragmentID: String) -> String {
        "\(kind.rawValue):\(fragmentID)"
    }

    static func kind(from itemID: String) -> PromptLibrarianWorkbenchItemKind? {
        itemID.split(separator: ":", maxSplits: 1).first.flatMap {
            PromptLibrarianWorkbenchItemKind(rawValue: String($0))
        }
    }

    static func fragmentID(from itemID: String) -> String? {
        let parts = itemID.split(separator: ":", maxSplits: 1).map(String.init)
        return parts.count == 2 ? parts[1] : nil
    }

    private func makeStore() throws -> PromptLibrarianStore {
        try PromptLibrarianStore(projectRoot: projectRoot)
    }

    private func mergedFragment(
        target: PromptLibrarianFragment,
        proposal: PromptLibrarianFragment
    ) -> PromptLibrarianFragment {
        var merged = target
        merged.body = [target.body, proposal.body]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        merged.tags = Array(Set(target.tags + proposal.tags)).sorted()
        merged.tokenBudget = target.tokenBudget + proposal.tokenBudget
        merged.members = mergedMembers(target.members, proposal.members)
        merged.support = supportCount(for: target) + supportCount(for: proposal)
        merged.tokensSaved = (target.tokensSaved ?? 0) + (proposal.tokensSaved ?? 0)
        merged.monthlySavingsUSD = (target.monthlySavingsUSD ?? 0) + (proposal.monthlySavingsUSD ?? 0)
        merged.score = max(target.score ?? 0, proposal.score ?? 0)
        return merged
    }

    private func mergedMembers(_ lhs: [String]?, _ rhs: [String]?) -> [String]? {
        let merged = Array(Set((lhs ?? []) + (rhs ?? []))).sorted()
        return merged.isEmpty ? nil : merged
    }
}
