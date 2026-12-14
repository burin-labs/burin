//
//  ReceiptStore.swift
//  BurinCore
//
//  Tail-watcher and in-memory cache for `ToolCallReceipt` JSONL files
//  emitted by Harn's `with_audit_log` middleware (harn#1694). Each
//  audited tool call appends a single JSON line to
//  `<root>/.burin/receipts/<session_id>.jsonl` (preferred) or
//  `<root>/.harn/receipts/<session_id>.jsonl` (Harn's default sink).
//  Harnpack importers write one JSON object per file as
//  `<root>/.burin/receipts/harnpack-<id>-<digest>.json` (bc#6557).
//
//  This is the cross-platform half of the IDE audit-trail panel.
//  UI rendering lives in `BurinApp/Views/AuditTrail/`;
//  this file does only file watching, JSONL parsing, and incremental
//  state management — no AppKit/SwiftUI dependencies.
//

import Foundation

#if canImport(Combine)
import Combine
#endif

// MARK: - Public model

/// A single audited tool call. Mirrors `HarnToolCallReceipt` from the
/// vendored protocol bindings, decoded eagerly into a UI-friendly shape.
///
/// `HarnToolCallReceipt` is the canonical source — we re-export the
/// generated type here behind a type alias plus convenience derived
/// fields. This keeps consumers off the raw codable struct (which is
/// shared with every other protocol payload) while honoring the
/// "vendor the receipt type once" constraint from #811.
public struct AuditReceipt: Hashable, Sendable, Identifiable {

    /// Stable id for SwiftUI lists: tool_call_id is unique per session,
    /// and session_id is already namespaced by file. The combination is
    /// globally unique across all sessions a user has open.
    public var id: String { "\(sessionId):\(toolCallId)" }

    public let raw: HarnToolCallReceipt

    public init(raw: HarnToolCallReceipt) {
        self.raw = raw
    }

    public var sessionId: String { raw.sessionId }
    public var toolCallId: String { raw.toolCallId }
    public var toolName: String { raw.toolName }
    public var reason: String? { raw.reason }
    public var kind: String? { raw.kind }
    public var executor: HarnToolCallReceiptExecutor? { raw.executor }
    public var status: HarnToolCallReceiptStatus { raw.status }
    public var errorCategory: String? { raw.errorCategory }
    public var durationMs: Int { raw.durationMs }
    public var iteration: Int { raw.iteration }
    public var turnIndex: Int? { raw.turnIndex }
    public var emittedAt: String { raw.emittedAt }
    public var model: String? { raw.model }
    public var provider: String? { raw.provider }
    public var audit: HarnACPValue { raw.audit }

    /// Audit layers traversed by the middleware chain. Harn emits these
    /// as either a string array (`["consent", "audit_log"]`) or a list
    /// of dicts with a `name` field, depending on the configuration.
    /// We flatten both into a stable string list for the UI.
    public var auditLayers: [String] {
        guard case .object(let dict) = audit else { return [] }
        guard let layersValue = dict["layers"] else { return [] }
        switch layersValue {
        case .array(let values):
            return values.compactMap { layer -> String? in
                switch layer {
                case .string(let name):
                    return name
                case .object(let layerDict):
                    return layerDict["name"]?.stringValue
                default:
                    return nil
                }
            }
        default:
            return []
        }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(raw.emittedAt)
    }

    public static func == (lhs: AuditReceipt, rhs: AuditReceipt) -> Bool {
        lhs.raw == rhs.raw
    }
}

// MARK: - Decoder

/// Decodes a single JSONL line into an `AuditReceipt`. Returns `nil`
/// for blank lines so callers can use it directly inside a `compactMap`.
public enum AuditReceiptDecoder {

    public static func decode(line: String) throws -> AuditReceipt? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8) else { return nil }
        let receipt = try JSONDecoder().decode(HarnToolCallReceipt.self, from: data)
        return AuditReceipt(raw: receipt)
    }

    /// Decodes a whole JSONL file body. Malformed lines are skipped and
    /// counted; the caller can log how many records failed.
    public static func decode(jsonl: String) -> (receipts: [AuditReceipt], malformed: Int) {
        var receipts: [AuditReceipt] = []
        var malformed = 0
        for line in jsonl.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" }) {
            do {
                if let receipt = try decode(line: String(line)) {
                    receipts.append(receipt)
                }
            } catch {
                malformed += 1
            }
        }
        return (receipts, malformed)
    }
}

// MARK: - ReceiptStore

private let receiptStoreLogger = BurinLogger(
    subsystem: "com.burin.code",
    category: "AuditReceipts"
)

#if canImport(Combine)
public typealias ReceiptStoreObservableConformance = Combine.ObservableObject
#else
/// Empty marker so the class declaration stays valid on Linux/Windows
/// where Combine isn't available.
public protocol ReceiptStoreObservableConformance: AnyObject {}
#endif

/// Tails session streams (`.jsonl`) and harnpack documents (`.json`)
/// under `.burin/receipts/` and `.harn/receipts/`.
///
/// On Apple platforms this is an `ObservableObject` so SwiftUI views
/// can bind directly. On Linux/Windows we still publish `receipts`
/// behind a lock and expose a polling API.
public final class ReceiptStore: ReceiptStoreObservableConformance, @unchecked Sendable {

    /// Project root we tail under. Mirrors how `Daemon/FileSystemWatcher`
    /// is wired (one watcher per workspace).
    public let projectRoot: URL

    /// Optional cloud source — when set, receipts from both sources
    /// merge into the same store, deduped by `(sessionId, toolCallId)`.
    public weak var cloudSource: AnyObject?

    /// All receipts seen so far, newest last. Use `receipts(for:)` to
    /// filter by session. `@Published` on Apple platforms so SwiftUI
    /// observers re-render on each append.
    #if canImport(Combine)
    @Published public var receipts: [AuditReceipt] = []
    #else
    public var receipts: [AuditReceipt] = []
    #endif

    /// Indexed lookup for dedupe. Keyed by `AuditReceipt.id`.
    private var seenIds: Set<String> = []

    /// Per-file byte offset we've already parsed. Keeps incremental
    /// re-parses O(new bytes) instead of O(file size).
    private var fileOffsets: [URL: UInt64] = [:]

    private let watcher: FileSystemWatcher
    private let lock = NSLock()
    private let fileManager = FileManager.default

    public init(projectRoot: URL) {
        self.projectRoot = projectRoot
        // Watch the project root with the standard excludes; receipts
        // dirs are inside `.burin/` and `.harn/` so we explicitly
        // *un-exclude* both by trimming them from the default set.
        var excluded = FileSystemWatcher.defaultExcludedDirs
        excluded.remove(".burin")
        // ".harn" is not in defaultExcludedDirs but be explicit.
        excluded.remove(".harn")
        self.watcher = FileSystemWatcher(
            path: projectRoot.path,
            excludedDirs: excluded,
            debounceInterval: 0.25
        )
    }

    deinit {
        watcher.stop()
    }

    /// Begin tailing. Existing files are scanned once on start; future
    /// appends arrive via the file watcher with ~250ms debounce.
    public func start() {
        // Initial scan.
        rescanAllFiles()

        watcher.onChange = { [weak self] changedPaths in
            guard let self = self else { return }
            // Filter to JSONL files inside a receipts dir. The watcher
            // emits absolute paths.
            let interesting = changedPaths.filter { path in
                Self.isReceiptJSONL(path: path)
            }
            guard !interesting.isEmpty else { return }
            for path in interesting {
                self.ingestFile(at: URL(fileURLWithPath: path))
            }
        }
        watcher.start()
    }

    public func stop() {
        watcher.stop()
    }

    /// Returns receipts for a given session, in emission order
    /// (file-append order — which the writer guarantees is monotonic).
    public func receipts(for sessionId: String) -> [AuditReceipt] {
        lock.lock()
        defer { lock.unlock() }
        return receipts.filter { $0.sessionId == sessionId }
    }

    // MARK: - Internal

    /// Public for tests — synchronously re-read every receipt JSONL
    /// under both `.burin/receipts/` and `.harn/receipts/`. Idempotent.
    public func rescanAllFiles() {
        for relativeDir in ["\(Self.burinReceiptsDir)", "\(Self.harnReceiptsDir)"] {
            let dir = projectRoot.appendingPathComponent(relativeDir, isDirectory: true)
            guard let entries = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in entries where Self.isReceiptExtension(url.pathExtension) {
                ingestFile(at: url)
            }
        }
    }

    /// Incremental ingest — reads only bytes appended since the last
    /// pass through this file.
    private func ingestFile(at url: URL) {
        let resolved = url.standardizedFileURL
        // Pre-flight: only operate on files we recognize.
        guard Self.isReceiptJSONL(path: resolved.path) else { return }

        let body: String
        let previousOffset: UInt64
        do {
            let handle = try FileHandle(forReadingFrom: resolved)
            defer { try? handle.close() }

            lock.lock()
            previousOffset = fileOffsets[resolved, default: 0]
            lock.unlock()

            try handle.seek(toOffset: previousOffset)
            let remaining = handle.readDataToEndOfFile()
            guard let chunk = String(data: remaining, encoding: .utf8) else { return }
            body = chunk

            let newOffset = previousOffset + UInt64(remaining.count)
            lock.lock()
            fileOffsets[resolved] = newOffset
            lock.unlock()
        } catch {
            receiptStoreLogger.warning(
                "ingest failed for \(resolved.path): \(error.localizedDescription)"
            )
            return
        }

        let (parsed, malformed) = AuditReceiptDecoder.decode(jsonl: body)
        if malformed > 0 {
            receiptStoreLogger.warning(
                "skipped \(malformed) malformed receipt(s) in \(resolved.lastPathComponent)"
            )
        }
        if parsed.isEmpty { return }
        appendDedup(parsed)
    }

    private func appendDedup(_ batch: [AuditReceipt]) {
        var fresh: [AuditReceipt] = []
        lock.lock()
        for receipt in batch where !seenIds.contains(receipt.id) {
            seenIds.insert(receipt.id)
            fresh.append(receipt)
        }
        lock.unlock()
        guard !fresh.isEmpty else { return }

        // Mutate the published list on the main thread when Combine
        // is available so SwiftUI subscribers stay on-thread, and under
        // `lock` so cross-thread `receipts(for:)` readers never race the
        // append on the underlying Array (concurrent read/append is UB).
        #if canImport(Combine)
        if Thread.isMainThread {
            lock.lock()
            defer { lock.unlock() }
            self.receipts.append(contentsOf: fresh)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                self.receipts.append(contentsOf: fresh)
            }
        }
        #else
        lock.lock()
        receipts.append(contentsOf: fresh)
        lock.unlock()
        #endif
    }

    // MARK: - Static helpers

    static let burinReceiptsDir = ".burin/receipts"
    static let harnReceiptsDir = ".harn/receipts"
    public static let sessionReceiptExtension = "jsonl"
    public static let harnpackReceiptExtension = "json"

    /// Filename the Swift and Rust harnpack writers must emit so the
    /// audit trail can ingest the document. One owner for the shape.
    public static func harnpackReceiptFileName(bundleId: String, digestPrefix: String) -> String {
        "harnpack-\(bundleId)-\(digestPrefix).\(harnpackReceiptExtension)"
    }

    static func isInsideReceiptsDir(_ path: String) -> Bool {
        path.contains("/\(burinReceiptsDir)/") || path.contains("/\(harnReceiptsDir)/")
    }

    /// Harn `with_audit_log` session stream: one JSON object per line.
    static func isSessionReceiptStream(path: String) -> Bool {
        URL(fileURLWithPath: path).pathExtension == sessionReceiptExtension
            && isInsideReceiptsDir(path)
    }

    /// One JSON object per harnpack import, written by IDE and TUI.
    static func isHarnpackReceiptDocument(path: String) -> Bool {
        URL(fileURLWithPath: path).pathExtension == harnpackReceiptExtension
            && isInsideReceiptsDir(path)
    }

    static func isReceiptExtension(_ ext: String) -> Bool {
        ext == sessionReceiptExtension || ext == harnpackReceiptExtension
    }

    static func isReceiptJSONL(path: String) -> Bool {
        isSessionReceiptStream(path: path) || isHarnpackReceiptDocument(path: path)
    }
}
