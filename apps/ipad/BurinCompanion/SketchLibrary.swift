import BurinCompanionKit
import CryptoKit
import Foundation
import Observation
import PencilKit
import UIKit

struct NotebookRegion: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case ink, reply, question }
    var id = UUID()
    var kind: Kind = .ink
    var revision: UInt64 = 0
    var inkAsset: String?
    /// Unsaved ink only; the manifest persists a verified asset reference.
    var ink: Data?
    var hasInk = false
    var committed = false
    var note = ""
    var background: CompanionIllustration?
    var question: Question?
    var parentRegionID: UUID?
}

struct SketchDocument: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var title: String
    var regions: [NotebookRegion]
    var createdAt: Date
    var updatedAt: Date
    var sentAt: Date?
    var target: CompanionTarget?
    var automaticCorrections = false
    var anchors: [WorkIntent.Anchor]?
    var isEmpty: Bool { regions.allSatisfy { !$0.hasInk } }
}

/// Owns authored ink and unsent work. Accepted execution history stays in Harn.
/// Only visible paper regions decode PencilKit data into live canvases.
@MainActor
@Observable
final class SketchLibrary {
    struct Outgoing: Codable, Equatable, Sendable {
        var submission: Submission
        var thumbnail: Data?
        var sourceID: String
        var strokeIDs: Set<String>?
        var ink: Data?
        var cancellationRequested: Bool?
        var acceptedTarget: CompanionTarget?
        var transmissionAttempted: Bool? = false
    }
    private struct State: Codable, Sendable {
        var sketches: [SketchDocument]
        var outbox: [Outgoing]
        var pendingStops: [CompanionControl]?
    }
    private struct LegacySketch: Decodable {
        var id: UUID
        var title: String
        var pages: [Data]
        var createdAt: Date
        var updatedAt: Date
    }

    private(set) var sketches: [SketchDocument]
    private(set) var outbox: [Outgoing]
    private(set) var pendingStops: [CompanionControl]
    private var writingControls = 0
    private var controlsPersisted = true
    var stopsReadyForTransport: [CompanionControl] { writingControls == 0 && controlsPersisted ? pendingStops : [] }
    var withdrawalsReadyForTransport: [Outgoing] { writingControls == 0 && controlsPersisted ? outbox.filter { $0.cancellationRequested == true } : [] }
    private(set) var saveError: String?
    var selectedID: UUID
    private let url: URL
    private let persistence = Persistence()
    private var saveTask: Task<Void, Never>?
    private var revision: UInt64 = 0
    private var loadFailed = false

    init(url: URL = SketchLibrary.defaultURL) {
        self.url = url
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try? Data(contentsOf: url)
        let loaded = data.flatMap { try? decoder.decode(State.self, from: $0) }
        // Import existing authored pages once; new writes use region assets.
        let imported = data.flatMap { try? decoder.decode([LegacySketch].self, from: $0) }?.map { old in
            SketchDocument(id: old.id, title: old.title, regions: old.pages.enumerated().map { index, ink in
                NotebookRegion(id: index == 0 ? old.id : UUID(), ink: ink, hasInk: (try? PKDrawing(data: ink).strokes.isEmpty) == false)
            }, createdAt: old.createdAt, updatedAt: old.updatedAt)
        }
        let documents = loaded?.sketches ?? imported ?? []
        let initial = documents.isEmpty ? [Self.blank(number: 1)] : documents
        sketches = initial
        outbox = loaded?.outbox ?? []
        pendingStops = loaded?.pendingStops ?? []
        selectedID = initial[0].id
        if data != nil, loaded == nil, imported == nil {
            loadFailed = true
            saveError = "The saved notebook could not be read. Its file has been preserved."
        }
    }

    static var defaultURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sketches.json")
    }
    var selected: SketchDocument { sketches.first { $0.id == selectedID } ?? sketches[0] }

    @discardableResult
    func newSketch(target: CompanionTarget? = nil, title: String? = nil) -> SketchDocument {
        var document = Self.blank(number: sketches.count + 1)
        document.target = target
        if let title { document.title = title }
        sketches.insert(document, at: 0)
        selectedID = document.id
        scheduleSave()
        return document
    }

    func delete(_ id: UUID) {
        sketches.removeAll { $0.id == id }
        if sketches.isEmpty { sketches = [Self.blank(number: 1)] }
        if !sketches.contains(where: { $0.id == selectedID }) { selectedID = sketches[0].id }
        scheduleSave()
    }

    func drawing(for region: NotebookRegion) throws -> PKDrawing {
        if let ink = region.ink { return try PKDrawing(data: ink) }
        guard let asset = region.inkAsset else { return PKDrawing() }
        guard asset.count == 64, asset.allSatisfy(\.isHexDigit) else { throw CocoaError(.fileReadCorruptFile) }
        let data = try Data(contentsOf: assetDirectory.appendingPathComponent(asset))
        guard Self.digest(data) == asset else { throw CocoaError(.fileReadCorruptFile) }
        return try PKDrawing(data: data)
    }

    func updateRegion(documentID: UUID, regionID: UUID, drawing: PKDrawing, note: String) {
        guard let doc = sketches.firstIndex(where: { $0.id == documentID }),
              let page = sketches[doc].regions.firstIndex(where: { $0.id == regionID }),
              !sketches[doc].regions[page].committed else { return }
        let ink = drawing.dataRepresentation()
        let prior = sketches[doc].regions[page]
        let changed = prior.ink.map { $0 != ink } ?? (prior.inkAsset != Self.digest(ink))
        guard prior.note != note || changed else { return }
        sketches[doc].regions[page].ink = ink
        sketches[doc].regions[page].inkAsset = nil
        sketches[doc].regions[page].hasInk = !drawing.strokes.isEmpty
        sketches[doc].regions[page].note = note
        sketches[doc].regions[page].revision += 1
        sketches[doc].updatedAt = Date()
        scheduleSave()
    }

    func addRegion(documentID: UUID, background: CompanionIllustration? = nil) {
        guard let index = sketches.firstIndex(where: { $0.id == documentID }) else { return }
        sketches[index].regions.append(NotebookRegion(background: background))
        scheduleSave()
    }

    func retainLateInk(documentID: UUID, sourceRegionID: UUID, drawing: PKDrawing, note: String) {
        guard let doc = sketches.firstIndex(where: { $0.id == documentID }),
              let source = sketches[doc].regions.first(where: { $0.id == sourceRegionID }), source.committed,
              (try? self.drawing(for: source).dataRepresentation()) != drawing.dataRepresentation() else { return }
        if let page = sketches[doc].regions.lastIndex(where: { $0.parentRegionID == sourceRegionID && !$0.committed }) {
            sketches[doc].regions[page].ink = drawing.dataRepresentation()
            sketches[doc].regions[page].inkAsset = nil
            sketches[doc].regions[page].hasInk = !drawing.strokes.isEmpty
            sketches[doc].regions[page].note = note
            sketches[doc].regions[page].revision += 1
        } else {
            sketches[doc].regions.append(NotebookRegion(ink: drawing.dataRepresentation(), hasInk: !drawing.strokes.isEmpty, note: note, parentRegionID: sourceRegionID))
        }
        scheduleSave()
    }

    func bind(_ id: UUID, to target: CompanionTarget) {
        guard let index = sketches.firstIndex(where: { $0.id == id }), sketches[index].target != target,
              canBind(id, to: target) else { return }
        sketches[index].target = target
        scheduleSave()
    }

    func canBind(_ id: UUID, to target: CompanionTarget) -> Bool {
        guard let document = sketches.first(where: { $0.id == id }) else { return false }
        return document.target == target || canReassign(id)
    }

    func canReassign(_ id: UUID) -> Bool {
        guard let document = sketches.first(where: { $0.id == id }) else { return false }
        return document.sentAt == nil && !outbox.contains { $0.sourceID == id.uuidString }
    }

    @discardableResult
    func openNotebook(for target: CompanionTarget?, notebookID: UUID? = nil, title: String? = nil) -> SketchDocument {
        if let existing = sketches.first(where: { document in
            if let notebookID { return document.id == notebookID && (target.map { canBind(document.id, to: $0) } ?? true) }
            return target != nil && document.target == target
        }) {
            selectedID = existing.id
            if let target { bind(existing.id, to: target) }
            return selected
        }
        return newSketch(target: target, title: title)
    }

    func apply(_ binding: CompanionTaskBinding) {
        guard let index = sketches.firstIndex(where: { $0.id == binding.notebookID }),
              canBind(binding.notebookID, to: binding.target) else { return }
        sketches[index].target = binding.target
        sketches[index].title = binding.title
        sketches[index].anchors = binding.anchors
        scheduleSave()
    }

    func setAutomaticCorrections(_ id: UUID, enabled: Bool) {
        guard let index = sketches.firstIndex(where: { $0.id == id }) else { return }
        sketches[index].automaticCorrections = enabled
        scheduleSave()
    }

    func rename(_ id: UUID, to title: String) {
        guard let index = sketches.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sketches[index].title = trimmed
        scheduleSave()
    }

    func retainIllustration(_ reply: CompanionIllustration) throws {
        try reply.drawing.validate()
        guard let index = sketches.firstIndex(where: { $0.regions.contains(where: { $0.id == reply.regionID && $0.revision == reply.revision }) }),
              sketches[index].target == reply.target else { return }
        guard !sketches[index].regions.contains(where: { $0.kind == .reply && $0.background?.id == reply.id }) else { return }
        sketches[index].regions.append(NotebookRegion(kind: .reply, committed: true, note: reply.drawing.summary, background: reply))
        scheduleSave()
    }

    func retainQuestion(_ question: Question) {
        guard let index = sketches.firstIndex(where: { $0.target == question.target }),
              !sketches[index].regions.contains(where: { $0.question?.id == question.id }) else { return }
        sketches[index].regions.append(NotebookRegion(kind: .question, question: question))
        scheduleSave()
    }

    /// Immutable request bytes reach disk before opening the transport window.
    func retain(_ outgoing: Outgoing) async throws {
        let encoder = JSONEncoder()
        guard try encoder.encode(CompanionMessage.submit(outgoing.submission)).count <= CompanionWire.maxFrameBytes,
              try encoder.encode(CompanionMessage.withdraw(.init(submission: outgoing.submission))).count <= CompanionWire.maxFrameBytes else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        if let index = outbox.firstIndex(where: { $0.submission.id == outgoing.submission.id }) {
            let retained = outbox[index]
            guard retained.submission == outgoing.submission, retained.thumbnail == outgoing.thumbnail,
                  retained.sourceID == outgoing.sourceID, retained.strokeIDs == outgoing.strokeIDs,
                  retained.ink == outgoing.ink else { throw CocoaError(.validationMultipleErrors) }
        } else {
            guard outbox.count < 16 else { throw CocoaError(.fileWriteOutOfSpace) }
            let encoder = JSONEncoder()
            let pendingBytes = try outbox.reduce(0) { try $0 + encoder.encode($1).count }
            guard try pendingBytes + encoder.encode(outgoing).count <= 48 * 1024 * 1024 else { throw CocoaError(.fileWriteOutOfSpace) }
            outbox.append(outgoing)
        }
        try await flush()
    }

    func removeRequest(_ id: String, accepted: Bool = false, acceptedTarget: CompanionTarget? = nil) async throws {
        if accepted, let outgoing = outbox.first(where: { $0.submission.id == id }),
           let documentID = UUID(uuidString: outgoing.sourceID),
           let doc = sketches.firstIndex(where: { $0.id == documentID }) {
            sketches[doc].sentAt = Date()
            if let acceptedTarget { sketches[doc].target = acceptedTarget }
            if let intent = outgoing.submission.workIntent,
               let page = sketches[doc].regions.firstIndex(where: { $0.id == intent.regionID }) {
                // Edits made during admission become a new region; the
                // committed source keeps exactly the ink that was sent.
                if sketches[doc].regions[page].revision != intent.revision {
                    var later = sketches[doc].regions[page]
                    later.id = UUID()
                    later.parentRegionID = intent.regionID
                    sketches[doc].regions.append(later)
                }
                sketches[doc].regions[page].ink = outgoing.ink
                sketches[doc].regions[page].inkAsset = nil
                sketches[doc].regions[page].revision = intent.revision
                sketches[doc].regions[page].note = outgoing.submission.note ?? ""
                sketches[doc].regions[page].committed = true
                if sketches[doc].regions.allSatisfy(\.committed) { sketches[doc].regions.append(NotebookRegion()) }
            }
        }
        if let index = outbox.firstIndex(where: { $0.submission.id == id }), outbox[index].cancellationRequested == true {
            outbox[index].acceptedTarget = acceptedTarget ?? outbox[index].acceptedTarget
        } else {
            outbox.removeAll { $0.submission.id == id }
        }
        try await flush()
    }

    func requestCancellation(_ ids: Set<String>) async throws {
        writingControls += 1
        controlsPersisted = false
        defer { writingControls -= 1 }
        for index in outbox.indices where ids.contains(outbox[index].submission.id) {
            outbox[index].cancellationRequested = true
        }
        // A measured never-opened transport window can be cancelled locally.
        // Missing delivery metadata remains unresolved and goes to the Mac.
        try await flush()
        outbox.removeAll { ids.contains($0.submission.id) && $0.transmissionAttempted == false }
        try await flush()
    }

    func markTransmissionAttempted(_ id: String) async throws {
        guard let index = outbox.firstIndex(where: { $0.submission.id == id }) else { throw CocoaError(.fileReadNoSuchFile) }
        outbox[index].transmissionAttempted = true
        try await flush()
    }

    @discardableResult
    func retainStop(_ control: CompanionControl) async throws -> CompanionControl {
        writingControls += 1
        controlsPersisted = false
        defer { writingControls -= 1 }
        if let existing = pendingStops.first(where: { $0.target == control.target && $0.executionID == control.executionID }) {
            try await flush()
            return existing
        }
        guard pendingStops.count < 16 else { throw CocoaError(.fileWriteOutOfSpace) }
        pendingStops.append(control)
        try await flush()
        return control
    }

    func resolveStop(_ id: UUID) async throws {
        pendingStops.removeAll { $0.id == id }
        try await flush()
    }

    func resolveWithdrawal(_ id: String) async throws {
        outbox.removeAll { $0.submission.id == id && $0.cancellationRequested == true }
        try await flush()
    }

    func flush() async throws {
        guard !loadFailed else { throw CocoaError(.fileReadCorruptFile) }
        saveTask?.cancel()
        revision += 1
        let writing = revision
        do {
            let saved = try await persistence.write(State(sketches: sketches, outbox: outbox, pendingStops: pendingStops), revision: writing, to: url)
            if writing == revision, let saved {
                sketches = saved.sketches
                controlsPersisted = true
            }
            saveError = nil
        } catch {
            controlsPersisted = false
            saveError = "Your notebook could not be saved: \(error.localizedDescription)"
            throw error
        }
    }

    private var assetDirectory: URL { url.deletingLastPathComponent().appendingPathComponent("sketch-assets", isDirectory: true) }
    nonisolated private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func blank(number: Int) -> SketchDocument {
        let id = UUID()
        return SketchDocument(id: id, title: L10n.Sidebar.defaultSketchTitle(number), regions: [NotebookRegion(id: id)], createdAt: Date(), updatedAt: Date())
    }
    private func scheduleSave() {
        revision += 1
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            try? await flush()
        }
    }

    private actor Persistence {
        var lastRevision: UInt64 = 0
        func write(_ state: State, revision: UInt64, to url: URL) throws -> State? {
            guard revision > lastRevision else { return nil }
            var saved = state
            let directory = url.deletingLastPathComponent().appendingPathComponent("sketch-assets", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for doc in saved.sketches.indices {
                for page in saved.sketches[doc].regions.indices {
                    if let ink = saved.sketches[doc].regions[page].ink {
                        let hash = SketchLibrary.digest(ink)
                        let path = directory.appendingPathComponent(hash)
                        if !FileManager.default.fileExists(atPath: path.path) {
                            try ink.write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        } else {
                            guard SketchLibrary.digest(try Data(contentsOf: path)) == hash else { throw CocoaError(.fileReadCorruptFile) }
                        }
                        saved.sketches[doc].regions[page].inkAsset = hash
                        saved.sketches[doc].regions[page].ink = nil
                    }
                }
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(saved).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            lastRevision = revision
            return saved
        }
    }
}
