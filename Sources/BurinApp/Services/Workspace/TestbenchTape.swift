//
//  TestbenchTape.swift
//  BurinApp
//
//  Typed reader for Harn testbench tapes and annotation sidecars. The
//  native IDE consumes these models for replay inspection; Harn remains the
//  source of truth for producing tapes and validating annotation semantics.
//
//  Moved from BurinCore to BurinApp in #824 / P8 — only `BurinApp`
//  consumes these types (TestbenchReplayStore + TestbenchReplaySidebarView),
//  so the original cross-platform `BurinCore/Testbench/` home was vestigial.
//  Eval-pipeline orchestration that used to live next door now lives in
//  `Sources/BurinCore/Resources/pipelines/eval/`.
//

import BurinCore
import Foundation

// MARK: - Tape

public struct TestbenchTape: Sendable, Equatable {
    public let sourceURL: URL
    public let sidecarURL: URL
    public let header: TestbenchTapeHeader
    public let records: [TestbenchTapeRecord]
    public let annotations: TestbenchAnnotationTape?

    public init(
        sourceURL: URL,
        header: TestbenchTapeHeader,
        records: [TestbenchTapeRecord],
        annotations: TestbenchAnnotationTape? = nil
    ) {
        self.sourceURL = sourceURL
        self.sidecarURL = URL(fileURLWithPath: sourceURL.path + ".cas", isDirectory: true)
        self.header = header
        self.records = records.sorted { $0.seq < $1.seq }
        self.annotations = annotations
    }

    public static func load(from url: URL) throws -> TestbenchTape {
        let text = try String(contentsOf: url, encoding: .utf8)
        let parsed = try TestbenchTapeParser.parseTape(text)
        let annotationsURL = URL(fileURLWithPath: url.path + ".annotations.jsonl")
        let annotations = FileManager.default.fileExists(atPath: annotationsURL.path)
            ? try TestbenchAnnotationTape.load(from: annotationsURL)
            : nil
        return TestbenchTape(sourceURL: url, header: parsed.header, records: parsed.records, annotations: annotations)
    }

    public var summary: TestbenchTapeSummary { TestbenchTapeSummary(url: sourceURL) }

    public var maxSeq: UInt64 {
        records.last?.seq ?? 0
    }

    public var durationMs: Int64 {
        guard let first = records.first, let last = records.last else { return 0 }
        return max(0, last.virtualTimeMs - first.virtualTimeMs)
    }

    public func record(seq: UInt64) -> TestbenchTapeRecord? {
        records.first { $0.seq == seq }
    }

    public func records(upTo seq: UInt64) -> [TestbenchTapeRecord] {
        records.filter { $0.seq <= seq }
    }

    public func annotations(for seq: UInt64) -> [TestbenchTapeAnnotation] {
        annotations?.annotations.filter { $0.eventID == seq } ?? []
    }

    public func selectedSeq(progress: Double) -> UInt64 {
        guard !records.isEmpty else { return 0 }
        let clamped = min(max(progress, 0), 1)
        guard durationMs > 0 else {
            let idx = min(records.count - 1, Int((Double(records.count - 1) * clamped).rounded()))
            return records[idx].seq
        }
        let start = records[0].virtualTimeMs
        let target = start + Int64((Double(durationMs) * clamped).rounded())
        return records.last(where: { $0.virtualTimeMs <= target })?.seq ?? records[0].seq
    }

    public func progress(for seq: UInt64) -> Double {
        guard let record = record(seq: seq), let first = records.first, durationMs > 0 else { return 0 }
        return Double(record.virtualTimeMs - first.virtualTimeMs) / Double(durationMs)
    }

    public func resolvedPayload(for record: TestbenchTapeRecord) -> [String: HarnValue] {
        TestbenchPayloadResolver(sidecarURL: sidecarURL).resolve(record.payload)
    }

    public func redactedPayload(for record: TestbenchTapeRecord) -> [String: HarnValue] {
        TestbenchPayloadRedactor.redact(resolvedPayload(for: record))
    }

    public func prettyPayload(for record: TestbenchTapeRecord) -> String {
        TestbenchPayloadRedactor.prettyJSON(redactedPayload(for: record))
    }

    public func overlaySnapshot(upTo seq: UInt64) -> TestbenchOverlaySnapshot {
        var changesByPath: [String: TestbenchOverlayChange] = [:]
        let resolver = TestbenchPayloadResolver(sidecarURL: sidecarURL)
        for record in records(upTo: seq) {
            switch record.kind {
            case "file_write":
                guard let path = record.path else { continue }
                let payload = resolver.resolve(record.payload)
                let text = payload["text"]?.stringValue
                    ?? payload["content"]?.stringValue
                    ?? resolver.text(forHash: payload["content_hash"]?.stringValue)
                changesByPath[path] = TestbenchOverlayChange(
                    path: path,
                    kind: .write,
                    seq: record.seq,
                    virtualTimeMs: record.virtualTimeMs,
                    contentPreview: TestbenchPayloadRedactor.redactText(text)
                )
            case "file_delete":
                guard let path = record.path else { continue }
                changesByPath[path] = TestbenchOverlayChange(
                    path: path,
                    kind: .delete,
                    seq: record.seq,
                    virtualTimeMs: record.virtualTimeMs,
                    contentPreview: nil
                )
            default:
                continue
            }
        }
        return TestbenchOverlaySnapshot(changes: changesByPath.values.sorted { $0.path < $1.path })
    }

    public func llmFixtureJSONLines() throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let resolver = TestbenchPayloadResolver(sidecarURL: sidecarURL)
        return try records.compactMap { record in
            guard record.kind == "llm_call" else { return nil }
            let payload = resolver.resolve(record.payload)
            let response = payload["response"] ?? payload["result"] ?? payload["output"]
            guard let response else { return nil }
            let object: HarnValue
            if case .dict = response {
                object = response
            } else {
                object = .dict(["text": response])
            }
            let data = try encoder.encode(object)
            return String(data: data, encoding: .utf8)
        }
    }

}

public struct TestbenchTapeHeader: Sendable, Equatable {
    public let version: Int
    public let harnVersion: String?
    public let startedAtUnixMs: Int64?
    public let scriptPath: String?
    public let argv: [String]
    public let raw: [String: HarnValue]

    public init(raw: [String: HarnValue]) throws {
        guard raw["type"]?.stringValue == "header", case .int(let version)? = raw["version"], version >= 1 else {
            throw TestbenchTapeError.invalidHeader
        }
        self.version = version
        self.harnVersion = raw["harn_version"]?.stringValue
        self.startedAtUnixMs = raw["started_at_unix_ms"]?.int64Value
        self.scriptPath = raw["script_path"]?.stringValue
        self.argv = raw["argv"]?.stringListValue ?? []
        self.raw = raw
    }
}

public struct TestbenchTapeRecord: Identifiable, Sendable, Equatable {
    public var id: UInt64 { seq }
    public let seq: UInt64
    public let virtualTimeMs: Int64
    public let monotonicMs: Int64
    public let kind: String
    public let payload: [String: HarnValue]
    public let raw: [String: HarnValue]

    public init(raw: [String: HarnValue]) throws {
        guard raw["type"]?.stringValue == "record" else {
            throw TestbenchTapeError.invalidRecord
        }
        guard let seq = raw["seq"]?.uint64Value,
              let virtualTimeMs = raw["virtual_time_ms"]?.int64Value,
              let monotonicMs = raw["monotonic_ms"]?.int64Value else {
            throw TestbenchTapeError.invalidRecord
        }
        // Harn writes the record kind as a nested object tagged by its own
        // `kind` key; flat records carry the tag and fields at top level.
        var payload = raw.filter { key, _ in
            !["type", "seq", "virtual_time_ms", "monotonic_ms", "kind"].contains(key)
        }
        let kind: String
        switch raw["kind"] {
        case .string(let tag):
            kind = tag
        case .dict(let nested):
            guard let tag = nested["kind"]?.stringValue else { throw TestbenchTapeError.invalidRecord }
            kind = tag
            for (key, value) in nested where key != "kind" {
                payload[key] = value
            }
        default:
            throw TestbenchTapeError.invalidRecord
        }
        self.seq = seq
        self.virtualTimeMs = virtualTimeMs
        self.monotonicMs = monotonicMs
        self.kind = kind
        self.raw = raw
        self.payload = payload
    }

    public var path: String? {
        payload["path"]?.stringValue
    }

    public var displayTitle: String {
        if let path {
            return "\(kind) \(path)"
        }
        if let program = payload["program"]?.stringValue {
            return "\(kind) \(program)"
        }
        if let source = payload["source"]?.stringValue {
            return "\(kind) \(source)"
        }
        return kind
    }
}

public struct TestbenchTapeSummary: Identifiable, Sendable, Equatable {
    public var id: String { path }
    public let path: String
    public let displayName: String
    public let runID: String
    public let modifiedAt: Date?
    /// The Studio run file beside the tape, which names the run's task.
    let studioRun: StudioRunFile?
    /// The run's check, cost and wall time, once it has ended.
    let studioResult: StudioRunResult?

    /// From the file system alone: listing runs never parses a recording.
    public init(url: URL) {
        path = url.path
        displayName = url.lastPathComponent
        runID = url.deletingLastPathComponent().lastPathComponent
        modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        studioRun = StudioRunFile.load(tapePath: url.path)
        studioResult = StudioRunResult.load(tapePath: url.path)
    }
}

// MARK: - Annotation Sidecar

public struct TestbenchAnnotationTape: Sendable, Equatable {
    public let sourceURL: URL
    public let header: TestbenchAnnotationHeader
    public let annotations: [TestbenchTapeAnnotation]

    public static func load(from url: URL) throws -> TestbenchAnnotationTape {
        let text = try String(contentsOf: url, encoding: .utf8)
        let parsed = try TestbenchTapeParser.parseAnnotations(text)
        return TestbenchAnnotationTape(sourceURL: url, header: parsed.header, annotations: parsed.annotations)
    }
}

public struct TestbenchAnnotationHeader: Sendable, Equatable {
    public let schemaVersion: Int
    public let tapePath: String?
    public let tapeContentHash: String?
    public let harnVersion: String?
    public let raw: [String: HarnValue]

    public init(raw: [String: HarnValue]) throws {
        guard raw["type"]?.stringValue == "header" else {
            throw TestbenchTapeError.invalidAnnotationHeader
        }
        self.schemaVersion = raw["schema_version"]?.intValue ?? 0
        self.tapePath = raw["tape_path"]?.stringValue
        self.tapeContentHash = raw["tape_content_hash"]?.stringValue
        self.harnVersion = raw["harn_version"]?.stringValue
        self.raw = raw
    }
}

public struct TestbenchTapeAnnotation: Identifiable, Sendable, Equatable {
    public let id: String
    public let eventID: UInt64
    public let kind: String
    public let evidence: String?
    public let timestamp: String?
    public let raw: [String: HarnValue]

    public init(raw: [String: HarnValue]) throws {
        guard raw["type"]?.stringValue == "annotation" else {
            throw TestbenchTapeError.invalidAnnotation
        }
        guard let id = raw["id"]?.stringValue,
              let eventID = raw["event_id"]?.uint64Value,
              let kind = raw["kind"]?.stringValue else {
            throw TestbenchTapeError.invalidAnnotation
        }
        self.id = id
        self.eventID = eventID
        self.kind = kind
        self.evidence = raw["evidence"]?.stringValue
        self.timestamp = raw["timestamp"]?.stringValue
        self.raw = raw
    }
}

// MARK: - Overlay

public struct TestbenchOverlaySnapshot: Sendable, Equatable {
    public let changes: [TestbenchOverlayChange]

    public init(changes: [TestbenchOverlayChange]) {
        self.changes = changes
    }

    public var unifiedDiffPreview: String {
        guard !changes.isEmpty else { return "" }
        return changes.map(\.unifiedDiffPreview).joined(separator: "\n")
    }
}

public struct TestbenchOverlayChange: Identifiable, Sendable, Equatable {
    public enum Kind: String, Sendable {
        case write
        case delete
    }

    public var id: String { path }
    public let path: String
    public let kind: Kind
    public let seq: UInt64
    public let virtualTimeMs: Int64
    public let contentPreview: String?

    public var unifiedDiffPreview: String {
        switch kind {
        case .write:
            let body = (contentPreview ?? "[content recorded by hash only]")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { "+\($0)" }
                .joined(separator: "\n")
            return "--- a/\(path)\n+++ b/\(path)\n\(body)"
        case .delete:
            return "--- a/\(path)\n+++ /dev/null\n-[deleted in overlay]"
        }
    }
}

// MARK: - Discovery / Fixture Export

public enum TestbenchTapeDiscovery {
    public static func discover(projectRoot: String) -> [TestbenchTapeSummary] {
        let root = URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".harn-runs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let urls = discoverTapeURLs(under: root)
        return urls.map(TestbenchTapeSummary.init(url:)).sorted { lhs, rhs in
            switch (lhs.modifiedAt, rhs.modifiedAt) {
            case let (l?, r?): return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.path < rhs.path
            }
        }
    }

    public static func discoverTapeURLs(under root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var urls: [URL] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            let name = url.lastPathComponent
            if name == "tape.bin" || name.hasSuffix(".tape") || name.hasSuffix(".testbench-tape") {
                urls.append(url)
            }
        }
        return urls
    }
}

public enum TestbenchReplayFixtureWriter {
    public static func writeLLMFixture(fromTapeAt tapeURL: URL, toDirectory directory: URL) throws -> URL? {
        let tape = try TestbenchTape.load(from: tapeURL)
        let lines = try tape.llmFixtureJSONLines()
        guard !lines.isEmpty else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = stableFixtureName(for: tapeURL)
        let outputURL = directory.appendingPathComponent(name, isDirectory: false)
        try (lines.joined(separator: "\n") + "\n").write(to: outputURL, atomically: true, encoding: .utf8)
        return outputURL
    }

    private static func stableFixtureName(for url: URL) -> String {
        let raw = url.path.replacingOccurrences(of: "/", with: "_")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let sanitized = raw.unicodeScalars
            .map { allowed.contains($0) ? String($0) : "_" }
            .joined()
        return "\(sanitized)-llm.jsonl"
    }
}

// MARK: - Internals

public enum TestbenchTapeError: LocalizedError, Equatable {
    case emptyTape
    case invalidHeader
    case invalidRecord
    case invalidAnnotationHeader
    case invalidAnnotation
    case invalidJSONLine(Int)

    public var errorDescription: String? {
        switch self {
        case .emptyTape:
            return String(localized: "This recording is empty.")
        case .invalidHeader:
            return String(localized: "This recording's header is invalid.")
        case .invalidRecord:
            return String(localized: "This recording has an invalid event.")
        case .invalidAnnotationHeader:
            return String(localized: "Testbench annotation header is invalid.")
        case .invalidAnnotation:
            return String(localized: "Testbench annotation record is invalid.")
        case .invalidJSONLine(let line):
            return String(localized: "Invalid JSON on line \(line).")
        }
    }
}

private enum TestbenchTapeParser {
    static func parseTape(_ text: String) throws -> (header: TestbenchTapeHeader, records: [TestbenchTapeRecord]) {
        let objects = try jsonObjects(from: text, allowComments: false, allowUnfinishedLastLine: true)
        guard let first = objects.first else { throw TestbenchTapeError.emptyTape }
        let header = try TestbenchTapeHeader(raw: first)
        let records = try objects.dropFirst().map(TestbenchTapeRecord.init(raw:))
        return (header, records)
    }

    static func parseAnnotations(
        _ text: String
    ) throws -> (header: TestbenchAnnotationHeader, annotations: [TestbenchTapeAnnotation]) {
        let objects = try jsonObjects(from: text, allowComments: true)
        guard let first = objects.first else { throw TestbenchTapeError.emptyTape }
        let header = try TestbenchAnnotationHeader(raw: first)
        let annotations = try objects.dropFirst().map(TestbenchTapeAnnotation.init(raw:))
        return (header, annotations)
    }

    /// `allowUnfinishedLastLine` drops a last line with no newline that isn't
    /// JSON yet: Harn streams a run tape, so a live or killed run can end mid-line.
    private static func jsonObjects(
        from text: String, allowComments: Bool, allowUnfinishedLastLine: Bool = false
    ) throws -> [[String: HarnValue]] {
        let decoder = JSONDecoder()
        var objects: [[String: HarnValue]] = []
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (offset, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if allowComments && trimmed.hasPrefix("#") { continue }
            guard let data = trimmed.data(using: .utf8),
                  let object = try? decoder.decode([String: HarnValue].self, from: data) else {
                // The text's final element follows the last newline, so it is unfinished.
                if allowUnfinishedLastLine, offset == lines.count - 1, offset > 0 { break }
                throw TestbenchTapeError.invalidJSONLine(offset + 1)
            }
            objects.append(object)
        }
        return objects
    }
}

private struct TestbenchPayloadResolver {
    let sidecarURL: URL

    func resolve(_ payload: [String: HarnValue]) -> [String: HarnValue] {
        var output: [String: HarnValue] = [:]
        for (key, value) in payload {
            output[key] = resolve(value)
        }
        if output["text"] == nil, let hash = output["content_hash"]?.stringValue, let text = text(forHash: hash) {
            output["text"] = .string(text)
        }
        return output
    }

    private func resolve(_ value: HarnValue) -> HarnValue {
        switch value {
        case .dict(let dict):
            var resolved: [String: HarnValue] = [:]
            for (key, child) in dict {
                resolved[key] = resolve(child)
            }
            if resolved["text"] == nil,
               let hash = resolved["content_hash"]?.stringValue,
               let text = text(forHash: hash) {
                resolved["text"] = .string(text)
            }
            return .dict(resolved)
        case .list(let items):
            return .list(items.map(resolve))
        default:
            return value
        }
    }

    func text(forHash hash: String?) -> String? {
        guard let hash, !hash.isEmpty else { return nil }
        let url = sidecarURL.appendingPathComponent(hash, isDirectory: false)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(bytes: data, encoding: .utf8)
    }
}

public enum TestbenchPayloadRedactor {
    public static func redact(_ payload: [String: HarnValue]) -> [String: HarnValue] {
        payload.mapValuesWithKeys { key, value in
            redact(value, key: key)
        }
    }

    public static func redact(_ value: HarnValue) -> HarnValue {
        redact(value, key: nil)
    }

    public static func prettyJSON(_ payload: [String: HarnValue]) -> String {
        let redacted = HarnValue.dict(payload)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(redacted),
              let text = String(data: data, encoding: .utf8) else {
            return String(describing: payload)
        }
        return text
    }

    fileprivate static func redact(_ value: HarnValue, key: String?) -> HarnValue {
        // A count under a key like `input_tokens` is not a secret.
        if let key, isSensitiveKey(key), !value.isScalarCount {
            return .string("[redacted]")
        }
        if let key, isHiddenReasoningKey(key) {
            return .string("[hidden]")
        }
        switch value {
        case .dict(let dict):
            return .dict(dict.mapValuesWithKeys { childKey, child in
                redact(child, key: childKey)
            })
        case .list(let items):
            return .list(items.map { redact($0, key: key) })
        case .string(let text):
            return .string(redactText(text) ?? text)
        default:
            return value
        }
    }

    fileprivate static func redactText(_ text: String?) -> String? {
        guard let text else { return nil }
        return CredentialSecretValueRedactor.redactValues(in: text)
    }

    private static func isSensitiveKey(_ key: String) -> Bool {
        let lowered = key.lowercased()
        let compact = lowered.filter { $0 != "_" && $0 != "-" }
        if compact == "protectedvalues" { return true }
        return ["secret", "token", "password", "credential", "api_key", "apikey", "authorization"]
            .contains { lowered.contains($0) }
    }

    private static func isHiddenReasoningKey(_ key: String) -> Bool {
        let lowered = key.lowercased()
        return lowered.contains("thinking") || lowered.contains("reasoning") || lowered.contains("hidden_chain")
    }
}

private extension Dictionary where Key == String, Value == HarnValue {
    func mapValuesWithKeys(_ transform: (String, HarnValue) -> HarnValue) -> [String: HarnValue] {
        var out: [String: HarnValue] = [:]
        for (key, value) in self {
            out[key] = transform(key, value)
        }
        return out
    }
}

private extension HarnValue {
    var isScalarCount: Bool {
        switch self {
        case .int, .float, .bool: return true
        default: return false
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .float(let value): return Int(value)
        default: return nil
        }
    }

    var int64Value: Int64? {
        intValue.map(Int64.init)
    }

    var uint64Value: UInt64? {
        guard let value = int64Value, value >= 0 else { return nil }
        return UInt64(value)
    }

    var stringListValue: [String]? {
        guard case .list(let items) = self else { return nil }
        return items.compactMap(\.stringValue)
    }
}
