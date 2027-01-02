import BurinCore
import CanvasCore
import CollaborationEngine
import Foundation

/// Manages canvas persistence to `.burin/canvas/{id}/` directories.
/// Each canvas has: snapshot.json (full state), oplog.jsonl (append-only ops), meta.json.
public class CanvasStore: @unchecked Sendable {
    private let projectRoot: String
    private let siteId: SiteID
    private var documents: [String: CanvasDocumentData] = [:]
    private let encoder: JSONEncoder
    private let compactEncoder: JSONEncoder
    private let decoder: JSONDecoder
    private let compactionThreshold = 500

    public init(projectRoot: String, siteId: SiteID) {
        self.projectRoot = projectRoot
        self.siteId = siteId
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.compactEncoder = JSONEncoder()
        self.compactEncoder.dateEncodingStrategy = .iso8601
        self.compactEncoder.outputFormatting = [.sortedKeys]
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: - Paths

    private static let folder = ".burin/canvas"

    private func dir(for canvasId: String) -> String { "\(Self.folder)/\(canvasId)" }
    private func snapshotPath(_ id: String) -> String { "\(dir(for: id))/snapshot.json" }
    private func oplogPath(_ id: String) -> String { "\(dir(for: id))/oplog.jsonl" }
    private func metaPath(_ id: String) -> String { "\(dir(for: id))/meta.json" }

    // MARK: - List

    /// List all canvases in this project by reading meta.json files.
    public func listCanvases() -> [CanvasMeta] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: full(Self.folder)) else { return [] }
        return entries.compactMap { entry in
            let path = full(metaPath(entry))
            guard let data = fm.contents(atPath: path),
                  let meta = try? decoder.decode(CanvasMeta.self, from: data) else { return nil }
            return meta
        }
    }

    // MARK: - Load

    /// Load a canvas by ID. Reads snapshot, then replays oplog entries.
    public func load(canvasId: String) -> CanvasDocumentData? {
        if let cached = documents[canvasId] { return cached }

        let fm = FileManager.default
        guard let snapshotData = fm.contents(atPath: full(snapshotPath(canvasId))),
              var doc = try? decoder.decode(CanvasDocumentData.self, from: snapshotData) else {
            return nil
        }

        // Replay oplog
        let ops = readOplog(canvasId: canvasId)
        for op in ops {
            doc.apply(op)
        }

        documents[canvasId] = doc
        return doc
    }

    /// Find the canvas associated with a file/folder path.
    public func canvasForPath(_ path: String) -> CanvasDocumentData? {
        let relativePath = path.hasPrefix(projectRoot)
            ? String(path.dropFirst(projectRoot.count + 1))
            : path
        let metas = listCanvases()
        guard let meta = metas.first(where: { $0.associatedPath == relativePath }) else {
            return nil
        }
        return load(canvasId: meta.id)
    }

    // MARK: - Create

    /// Create a new empty canvas.
    public func createCanvas(
        name: String,
        associatedPath: String? = nil
    ) -> CanvasDocumentData {
        let id = UUID().uuidString
        let now = Date()
        let doc = CanvasDocumentData(
            id: id,
            name: name,
            associatedPath: associatedPath,
            siteId: siteId.value,
            clock: LamportClock(0),
            createdAt: now,
            updatedAt: now
        )

        let meta = CanvasMeta(
            id: id,
            name: name,
            associatedPath: associatedPath,
            createdAt: now,
            updatedAt: now,
            siteId: siteId.value
        )

        try? write(encoder.encode(doc), to: snapshotPath(id))
        try? write(encoder.encode(meta), to: metaPath(id))
        // Create empty oplog
        try? write(Data(), to: oplogPath(id))

        documents[id] = doc
        return doc
    }

    // MARK: - Apply operation

    /// Apply an operation: update in-memory state and append to oplog.
    public func applyOp(_ op: CanvasOp) {
        guard var doc = documents[op.canvasId] ?? load(canvasId: op.canvasId) else { return }
        doc.apply(op)
        documents[op.canvasId] = doc

        appendToOplog(canvasId: op.canvasId, op: op)

        // Auto-compact if oplog is large
        let opCount = oplogLineCount(canvasId: op.canvasId)
        if opCount >= compactionThreshold {
            compact(canvasId: op.canvasId)
        }
    }

    // MARK: - Compact

    /// Rewrite snapshot from current state and truncate the oplog.
    public func compact(canvasId: String) {
        guard let doc = documents[canvasId] else { return }

        // Only truncate the oplog after the snapshot is durably written. If encoding or the
        // atomic write fails (disk full, bad perms, non-encodable coords), keep the stale
        // snapshot AND the oplog so no ops are lost — the oplog can still rebuild state.
        guard let snapshotData = try? encoder.encode(doc),
              (try? write(snapshotData, to: snapshotPath(canvasId))) != nil else { return }

        if var meta = readMeta(canvasId: canvasId) {
            meta.lastCompactedClock = doc.clock.counter
            meta.updatedAt = doc.updatedAt
            meta.name = doc.name
            try? write(encoder.encode(meta), to: metaPath(canvasId))
        }

        // Truncate oplog now that the snapshot is safely on disk.
        try? write(Data(), to: oplogPath(canvasId))
    }

    // MARK: - Delete

    /// Delete a canvas and its directory.
    public func deleteCanvas(canvasId: String) {
        documents.removeValue(forKey: canvasId)
        try? ProjectHousekeeping.removeTree(dir(for: canvasId), in: projectRoot)
    }

    // MARK: - In-memory access

    /// Get the in-memory document (without loading from disk).
    public func document(for canvasId: String) -> CanvasDocumentData? {
        documents[canvasId]
    }

    /// Update the in-memory document (for viewport changes that don't need ops).
    public func updateDocument(_ doc: CanvasDocumentData) {
        documents[doc.id] = doc
    }

    /// Save the current in-memory state to disk (for auto-save on close).
    public func save(canvasId: String) {
        compact(canvasId: canvasId)
    }

    // MARK: - Private helpers

    private func readOplog(canvasId: String) -> [CanvasOp] {
        guard let data = FileManager.default.contents(atPath: full(oplogPath(canvasId))),
              let content = String(data: data, encoding: .utf8) else { return [] }
        return content
            .split(separator: "\n")
            .compactMap { line in
                guard let lineData = line.data(using: .utf8) else { return nil }
                return try? decoder.decode(CanvasOp.self, from: lineData)
            }
    }

    private func appendToOplog(canvasId: String, op: CanvasOp) {
        guard let data = try? compactEncoder.encode(op) else { return }
        try? ProjectHousekeeping.append(data + Data("\n".utf8), to: oplogPath(canvasId), in: projectRoot)
    }

    private func write(_ data: Data, to path: String) throws {
        try ProjectHousekeeping.write(data, to: path, in: projectRoot)
    }

    private func full(_ path: String) -> String { "\(projectRoot)/\(path)" }

    private func oplogLineCount(canvasId: String) -> Int {
        guard let data = FileManager.default.contents(atPath: full(oplogPath(canvasId))),
              let content = String(data: data, encoding: .utf8) else { return 0 }
        return content.split(separator: "\n").count
    }

    private func readMeta(canvasId: String) -> CanvasMeta? {
        guard let data = FileManager.default.contents(atPath: full(metaPath(canvasId))) else {
            return nil
        }
        return try? decoder.decode(CanvasMeta.self, from: data)
    }
}
