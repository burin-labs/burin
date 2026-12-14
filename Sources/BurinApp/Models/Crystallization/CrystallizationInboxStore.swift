//
//  CrystallizationInboxStore.swift
//  burin
//
//  Backs the IDE's workflow-crystallization review surface (issue #276).
//  Discovers two artifact families on disk:
//
//    * `harn.crystallization.candidate.bundle` directories under
//      `<projectRoot>/.burin/crystallization/`
//    * `_type: "context_pack_suggestion"` JSON files under
//      `<projectRoot>/.burin/crystallization/context-packs/`
//
//  …and presents them in one inbox so the reviewer's accept/reject/snooze
//  flow does not depend on which artifact kind a candidate happens to be.
//
//  Decisions persist via `CrystallizationDecisionStore` so accepted or
//  rejected items do not reappear after a relaunch, and snoozed items
//  reappear once their snooze window expires.
//

import Foundation
import BurinCore

enum CrystallizationInboxEntrySource: Equatable {
    case projectScan
    case manualImport
}

enum CrystallizationInboxItem: Identifiable, Equatable {
    case workflow(CrystallizationInboxEntry)
    case contextPack(ContextPackInboxEntry)

    var id: String {
        switch self {
        case .workflow(let entry): return "workflow::\(entry.id)"
        case .contextPack(let entry): return "context-pack::\(entry.id)"
        }
    }

    var source: CrystallizationInboxEntrySource {
        switch self {
        case .workflow(let entry): return entry.source
        case .contextPack(let entry): return entry.source
        }
    }

    var displayTitle: String {
        switch self {
        case .workflow(let entry): return entry.displayTitle
        case .contextPack(let entry): return entry.displayTitle
        }
    }

    var decisionKey: (id: String, kind: CrystallizationDecisionKind) {
        switch self {
        case .workflow(let entry):
            return (entry.record.manifest.candidateId, .workflow)
        case .contextPack(let entry):
            return (entry.record.suggestion.suggestionId, .contextPack)
        }
    }
}

struct CrystallizationInboxEntry: Identifiable, Equatable {
    var id: String { directory }
    let directory: String
    let record: CrystallizationBundleRecord
    let source: CrystallizationInboxEntrySource

    var displayTitle: String {
        let title = record.manifest.title
        return title.isEmpty ? record.manifest.workflow.name : title
    }
}

struct ContextPackInboxEntry: Identifiable, Equatable {
    var id: String { record.suggestion.suggestionId }
    let path: String
    let record: ContextPackSuggestionRecord
    let source: CrystallizationInboxEntrySource

    var displayTitle: String {
        let title = record.suggestion.title
        return title.isEmpty ? record.suggestion.candidateManifest.name : title
    }
}

@MainActor
final class CrystallizationInboxStore: ObservableObject {

    typealias Entry = CrystallizationInboxEntry
    typealias Item = CrystallizationInboxItem

    /// Default bundle scan path under a project root, mirroring the layout
    /// `harn crystallize` is encouraged to write to in workspace tooling.
    static let defaultBundleSubpath = ".burin/crystallization"

    @Published private(set) var items: [Item] = []
    @Published var selectedID: String?
    @Published var includeHiddenDecisions: Bool = false
    @Published private(set) var lastError: String?
    @Published private(set) var isLoading = false

    private(set) var projectRoot: String?
    private let fileManager: FileManager
    private var decisionStore: CrystallizationDecisionStore?

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    var selectedItem: Item? {
        guard let selectedID else { return nil }
        return items.first { $0.id == selectedID }
    }

    var allDecisions: [CrystallizationDecisionEntry] {
        decisionStore?.allDecisions ?? []
    }

    func decision(for item: Item) -> CrystallizationDecisionEntry? {
        let key = item.decisionKey
        return decisionStore?.decision(forID: key.id, kind: key.kind)
    }

    func configure(projectRoot: String?) {
        self.projectRoot = projectRoot
        if let projectRoot, !projectRoot.isEmpty {
            do {
                self.decisionStore = try CrystallizationDecisionStore(projectRoot: projectRoot, fileManager: fileManager)
            } catch {
                self.decisionStore = nil
                self.lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        } else {
            self.decisionStore = nil
        }
        refresh()
    }

    /// Re-scan the project's `.burin/crystallization/` directory and merge
    /// with any manually-imported bundles or suggestions. Items that no
    /// longer exist on disk are dropped; the rest are re-decoded so warnings
    /// and redaction changes flow through.
    func refresh() {
        isLoading = true
        defer { isLoading = false }

        let collected = collectVisibleItems()
        items = collected
        if let selectedID, !items.contains(where: { $0.id == selectedID }) {
            self.selectedID = items.first?.id
        }
        if selectedID == nil {
            selectedID = items.first?.id
        }
    }

    private func collectVisibleItems() -> [Item] {
        let workflows = mergedWorkflows()
        let packs = mergedContextPacks()
        var collected: [Item] = workflows.map(Item.workflow) + packs.map(Item.contextPack)
        if !includeHiddenDecisions, let store = decisionStore {
            let now = Date()
            collected = collected.filter { item in
                let key = item.decisionKey
                return !store.isHidden(id: key.id, kind: key.kind, now: now)
            }
        }
        return collected
    }

    private func mergedWorkflows() -> [CrystallizationInboxEntry] {
        let manual = items.compactMap { item -> CrystallizationInboxEntry? in
            if case .workflow(let entry) = item, entry.source == .manualImport { return entry }
            return nil
        }
        var output: [CrystallizationInboxEntry] = []
        var seen: Set<String> = []
        if let projectRoot, !projectRoot.isEmpty {
            let scanRoot = (projectRoot as NSString).appendingPathComponent(Self.defaultBundleSubpath)
            for dir in CrystallizationBundleImporter.discoverBundles(under: scanRoot, fileManager: fileManager)
            where !seen.contains(dir) {
                if let record = decodeWorkflowQuietly(directory: dir) {
                    output.append(.init(directory: dir, record: record, source: .projectScan))
                    seen.insert(dir)
                }
            }
        }
        for entry in manual where !seen.contains(entry.directory) {
            if let record = decodeWorkflowQuietly(directory: entry.directory) {
                output.append(.init(directory: entry.directory, record: record, source: .manualImport))
                seen.insert(entry.directory)
            }
        }
        return output
    }

    private func mergedContextPacks() -> [ContextPackInboxEntry] {
        let manual = items.compactMap { item -> ContextPackInboxEntry? in
            if case .contextPack(let entry) = item, entry.source == .manualImport { return entry }
            return nil
        }
        var output: [ContextPackInboxEntry] = []
        var seen: Set<String> = []
        if let projectRoot, !projectRoot.isEmpty {
            let scanRoot = (projectRoot as NSString).appendingPathComponent(ContextPackSuggestionImporter.directorySubpath)
            for path in ContextPackSuggestionImporter.discover(under: scanRoot, fileManager: fileManager)
            where !seen.contains(path) {
                if let record = decodeContextPackQuietly(path: path) {
                    output.append(.init(path: path, record: record, source: .projectScan))
                    seen.insert(path)
                }
            }
        }
        for entry in manual where !seen.contains(entry.path) {
            if let record = decodeContextPackQuietly(path: entry.path) {
                output.append(.init(path: entry.path, record: record, source: .manualImport))
                seen.insert(entry.path)
            }
        }
        return output
    }

    /// Import a manually-chosen bundle directory. Surfaces a localized
    /// error message for the UI when validation fails. Successful imports
    /// are persisted in-memory only — re-launching the IDE re-derives them
    /// from the project scan.
    func importBundle(at directory: String) {
        do {
            let record = try CrystallizationBundleImporter.read(directory: directory, fileManager: fileManager)
            let entry = CrystallizationInboxEntry(directory: directory, record: record, source: .manualImport)
            upsertWorkflow(entry)
            selectedID = "workflow::\(directory)"
            lastError = nil
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func importContextPackSuggestion(at path: String) {
        do {
            let record = try ContextPackSuggestionImporter.read(path: path, fileManager: fileManager)
            let entry = ContextPackInboxEntry(path: path, record: record, source: .manualImport)
            upsertContextPack(entry)
            selectedID = "context-pack::\(record.suggestion.suggestionId)"
            lastError = nil
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func clearError() {
        lastError = nil
    }

    // MARK: - Decision actions

    @discardableResult
    func acceptWorkflow(
        entry: CrystallizationInboxEntry,
        destinationPath: String? = nil,
        editedWorkflowSource: String? = nil,
        overwrite: Bool = false
    ) -> CrystallizationAcceptanceResult? {
        guard let store = decisionStore else {
            lastError = "No project root configured."
            return nil
        }
        let dest = destinationPath ?? CrystallizationAcceptanceWriter.defaultDestination(
            projectRoot: projectRoot ?? "",
            manifest: entry.record.manifest
        )
        do {
            let result = try CrystallizationAcceptanceWriter.accept(
                record: entry.record,
                destinationPath: dest,
                editedWorkflowSource: editedWorkflowSource,
                overwrite: overwrite,
                fileManager: fileManager
            )
            try store.accept(
                id: entry.record.manifest.candidateId,
                kind: .workflow,
                destinationPath: result.workflowDestination
            )
            refresh()
            return result
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func acceptContextPack(
        entry: ContextPackInboxEntry,
        destinationPath: String? = nil,
        overwrite: Bool = false
    ) -> ContextPackAcceptanceResult? {
        guard let store = decisionStore else {
            lastError = "No project root configured."
            return nil
        }
        let dest = destinationPath ?? ContextPackAcceptanceWriter.defaultDestination(
            projectRoot: projectRoot ?? "",
            manifest: entry.record.suggestion.candidateManifest
        )
        do {
            let result = try ContextPackAcceptanceWriter.accept(
                record: entry.record,
                destinationPath: dest,
                overwrite: overwrite,
                fileManager: fileManager
            )
            try store.accept(
                id: entry.record.suggestion.suggestionId,
                kind: .contextPack,
                destinationPath: result.manifestDestination
            )
            refresh()
            return result
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return nil
        }
    }

    func rejectItem(_ item: Item, reason: String?) {
        guard let store = decisionStore else {
            lastError = "No project root configured."
            return
        }
        let key = item.decisionKey
        do {
            try store.reject(id: key.id, kind: key.kind, reason: reason)
            refresh()
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func snoozeItem(_ item: Item, until: Date) {
        guard let store = decisionStore else {
            lastError = "No project root configured."
            return
        }
        let key = item.decisionKey
        do {
            try store.snooze(id: key.id, kind: key.kind, until: until)
            refresh()
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func clearDecision(for item: Item) {
        guard let store = decisionStore else { return }
        let key = item.decisionKey
        do {
            try store.clear(id: key.id, kind: key.kind)
            refresh()
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: - Internals

    private func upsertWorkflow(_ entry: CrystallizationInboxEntry) {
        if let idx = items.firstIndex(where: {
            if case .workflow(let existing) = $0, existing.directory == entry.directory { return true }
            return false
        }) {
            items[idx] = .workflow(entry)
        } else {
            items.append(.workflow(entry))
        }
    }

    private func upsertContextPack(_ entry: ContextPackInboxEntry) {
        if let idx = items.firstIndex(where: {
            if case .contextPack(let existing) = $0,
               existing.record.suggestion.suggestionId == entry.record.suggestion.suggestionId { return true }
            return false
        }) {
            items[idx] = .contextPack(entry)
        } else {
            items.append(.contextPack(entry))
        }
    }

    private func decodeWorkflowQuietly(directory: String) -> CrystallizationBundleRecord? {
        do {
            return try CrystallizationBundleImporter.read(directory: directory, fileManager: fileManager)
        } catch {
            return nil
        }
    }

    private func decodeContextPackQuietly(path: String) -> ContextPackSuggestionRecord? {
        do {
            return try ContextPackSuggestionImporter.read(path: path, fileManager: fileManager)
        } catch {
            return nil
        }
    }
}
