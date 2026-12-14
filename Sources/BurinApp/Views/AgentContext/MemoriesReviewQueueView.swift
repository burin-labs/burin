//
//  MemoriesReviewQueueView.swift
//  burin
//
//  "What Burin learned about this project": every memory the agent reads,
//  where it came from, when it was last used and whether it held up, and a
//  Forget button. Reads and writes go through `ProjectMemoryClient`, the
//  same `knowledge/memory` pipeline the TUI `/memory` command runs.
//

import SwiftUI
import BurinCore

struct MemoriesReviewQueueView: View {
    let projectRoot: String
    @Binding var statusMessage: String?

    @State private var memories: [ProjectMemory] = []
    /// False until the first read finishes, so a slow read never shows as "nothing learned".
    @State private var loadedOnce = false
    /// Rows whose Keep, Don't keep or Forget is still being saved.
    @State private var saving: Set<String> = []
    /// Counts saves, so a read that began before one cannot put back what it changed.
    @State private var writes = 0
    /// Set when a store could not be read; the rows shown are then incomplete.
    @State private var loadProblem: String?
    @State private var newMemoryText = ""
    @State private var newMemoryScope: AgentMemoryScope = .project
    @State private var probeFacts: [HarnProbeFact] = []

    private var client: ProjectMemoryClient { ProjectMemoryClient(projectRoot: projectRoot) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            List {
                if let loadProblem {
                    Text(loadProblem)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.orange)
                        .textSelection(.enabled)
                } else if !loadedOnce {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(String(localized: "Reading what Burin learned…"))
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.secondary)
                    }
                } else if memories.isEmpty {
                    Text(String(localized: "Burin has not learned anything about this project yet."))
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
                ForEach(memories) { memory in
                    memoryRow(memory)
                }
                if !probeFacts.isEmpty {
                    Section("Probe facts") {
                        ForEach(probeFacts) { fact in
                            probeFactRow(fact)
                        }
                    }
                }
            }
            Divider()
            addBar
        }
        .task { await reload() }
    }

    private var header: some View {
        HStack {
            Text("What Burin learned about this project")
                .font(.burin(BurinFontSize.title, weight: .semibold))
            Spacer()
            Button("Refresh") { Task { await reload() } }
        }
        .padding(8)
    }

    private var addBar: some View {
        HStack(spacing: 8) {
            TextField("Tell Burin a rule for this project", text: $newMemoryText)
                .textFieldStyle(.burin)
                .onSubmit(addMemory)
            Picker("Scope", selection: $newMemoryScope) {
                Text("This project").tag(AgentMemoryScope.project)
                Text("Every project").tag(AgentMemoryScope.user)
            }
            .labelsHidden()
            .fixedSize()
            Button("Add", action: addMemory)
                .disabled(newMemoryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(8)
    }

    private func memoryRow(_ memory: ProjectMemory) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(memory.text)
                    .font(.burin(BurinFontSize.body))
                    .textSelection(.enabled)
                Spacer()
                if saving.contains(memory.id) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Saving…"))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
                // A correction given once waits here until the person keeps it
                // or gives it again in another session.
                if memory.status == .pending {
                    Button("Keep for this project") { setStatus(.accepted, for: memory) }
                        .controlSize(.small)
                    Button("Don’t keep") { setStatus(.rejected, for: memory) }
                        .controlSize(.small)
                }
                Button("Forget", role: .destructive) { forget(memory) }
                    .controlSize(.small)
            }
            .disabled(saving.contains(memory.id))
            HStack(spacing: 6) {
                metadataPill(Self.scopeLabel(memory.scope), tint: .secondary)
                metadataPill(memory.status.displayLabel, tint: Self.statusTint(memory.status))
                if let flag = memory.reviewFlag {
                    metadataPill(Self.label(for: flag), tint: .orange)
                }
            }
            detailLine(Self.originLine(memory))
                .help(memory.sourceSession.map { String(localized: "Session \($0.id)") } ?? "")
            detailLine(Self.lastUseLine(memory))
            if let demoted = Self.demotedLine(memory) {
                detailLine(demoted, tint: .orange)
            }
        }
        .padding(.vertical, 4)
    }

    private func detailLine(_ text: String, tint: Color = .secondary) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(tint)
            .textSelection(.enabled)
    }

    func metadataPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    // MARK: - Wording (matches the TUI `/memory list` lines)

    static func scopeLabel(_ scope: AgentMemoryScope) -> String {
        scope == .project ? String(localized: "This project") : String(localized: "Every project")
    }

    static func statusTint(_ status: AgentMemoryStatus) -> Color {
        switch status {
        case .pending: return .orange
        case .accepted: return .green
        case .rejected: return .gray
        }
    }

    static func originLine(_ memory: ProjectMemory) -> String {
        let how: String
        switch memory.origin {
        case .learnedFromCommands: how = String(localized: "learned from commands it ran")
        case .userAuthored: how = String(localized: "in your own words")
        case .suggested: how = String(localized: "suggested by the agent")
        }
        guard memory.sourceSession != nil else { return how.prefix(1).uppercased() + how.dropFirst() }
        return String.localizedStringWithFormat(String(localized: "From an earlier session, %@"), how)
    }

    static func lastUseLine(_ memory: ProjectMemory) -> String {
        guard let use = memory.lastUse else { return String(localized: "Not used yet") }
        let verdict: String
        switch use.verdict {
        case .confirmed: verdict = String(localized: "it worked")
        case .contradicted: verdict = String(localized: "it did not work")
        case .given: verdict = String(localized: "given, not checked")
        }
        return String.localizedStringWithFormat(String(localized: "Last used %@: %@"), day(use.at), verdict)
    }

    static func demotedLine(_ memory: ProjectMemory) -> String? {
        guard memory.isDemoted else { return nil }
        let reason = memory.demotedReason ?? String(localized: "it stopped working")
        return String.localizedStringWithFormat(
            String(localized: "Set aside %@: %@"), day(memory.demotedAt ?? ""), reason
        )
    }

    static func label(for flag: AgentMemoryReviewFlag) -> String {
        switch flag {
        case .expired: return String(localized: "Expired")
        case .reviewDue: return String(localized: "Review due")
        }
    }

    private static func day(_ iso: String) -> String { String(iso.prefix(10)) }

    // MARK: - Actions

    func reload() async {
        let started = writes
        do {
            let listing = try await client.list()
            guard writes == started else { return }
            memories = listing.memories
            loadProblem = listing.isComplete ? nil : String.localizedStringWithFormat(
                String(localized: "Some of what Burin learned could not be read, so this list is incomplete. %@"),
                listing.unavailableReason ?? ""
            )
        } catch {
            memories = []
            loadProblem = String(localized: "Burin could not read what it learned. Try again in a moment.")
        }
        loadedOnce = true
        let registry = await LibrarianRegistryBuilder.makeAppRegistry()
        probeFacts = await registry.query(
            LibrarianQuery(lane: .harnFacts, projectRoot: projectRoot)
        ).compactMap { record -> LibrarianHarnFact? in
            if case let .harnFact(value) = record { return value }
            return nil
        }.map(Self.toProbeFact)
    }

    private static func toProbeFact(_ fact: LibrarianHarnFact) -> HarnProbeFact {
        HarnProbeFact(
            id: fact.id,
            claim: fact.claim,
            probeKind: fact.probeKind,
            command: fact.command,
            storedAt: fact.storedAt,
            confidence: fact.confidence,
            evidence: fact.evidence.map { evidence in
                HarnProbeFact.Evidence(
                    id: evidence.id,
                    kind: evidence.kind,
                    ref: evidence.ref,
                    snippet: evidence.snippet
                )
            }
        )
    }

    private func addMemory() {
        let text = newMemoryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let scope = newMemoryScope
        perform(String(localized: "Burin will follow this rule.")) {
            _ = try await client.add(text: text, scope: scope)
            newMemoryText = ""
        }
    }

    private func forget(_ memory: ProjectMemory) {
        perform(String(localized: "Forgot it. Burin will not use or re-learn it."), row: memory.id) {
            try await client.forget(id: memory.id, scope: memory.scope)
            memories.removeAll { $0.id == memory.id }
        }
    }

    private func setStatus(_ status: AgentMemoryStatus, for memory: ProjectMemory) {
        let success = status == .accepted
            ? String(localized: "Kept for this project.")
            : String(localized: "Not kept. Burin will not use it.")
        perform(success, row: memory.id) {
            // The saved record is the row's new state; no reload follows.
            let saved = try await client.setStatus(id: memory.id, scope: memory.scope, status: status)
            if let index = memories.firstIndex(where: { $0.id == saved.id }) {
                memories[index] = saved
            }
        }
    }

    private func perform(
        _ success: String,
        row: String? = nil,
        _ change: @escaping @MainActor () async throws -> Void
    ) {
        if let row { saving.insert(row) }
        writes += 1
        Task { @MainActor in
            var settled = false
            do {
                try await change()
                statusMessage = success
                // A row change already applied the saved record, so another
                // pipeline run to re-read the list would only repeat it.
                settled = row != nil
            } catch {
                statusMessage = error.localizedDescription
            }
            if let row { saving.remove(row) }
            if !settled { await reload() }
        }
    }
}
