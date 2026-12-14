//
//  CodemodBatchPreview.swift
//  burin
//

import Foundation
import BurinCore
import LSPClient

struct CodemodBatchPreview: Equatable, Identifiable {
    let id: String
    let status: String
    let dryRun: Bool
    let message: String
    let previewID: String
    let changes: [CodemodPreviewChange]
    let safetyBuckets: [HarnDiagnosticSafety: Int]
    let errors: [CodemodPreviewError]

    var safeChanges: [CodemodPreviewChange] {
        changes.filter { $0.safety.supportsOneClickApply }
    }

    var reviewableChanges: [CodemodPreviewChange] {
        changes.filter(\.canApplyAfterReview)
    }

    var needsHumanChanges: [CodemodPreviewChange] {
        changes.filter { $0.safety == .needsHuman }
    }

    static func parse(toolName: String, rawOutput: ACPValue?) -> CodemodBatchPreview? {
        guard toolName == "run_codemod",
              let object = rawOutput?.codemodJSONObject else {
            return nil
        }
        let changes = Self.changeArray(from: object["diffs"])
        guard !changes.isEmpty else { return nil }
        let previewID = object.stringValue(for: "preview_id") ?? ""
        return CodemodBatchPreview(
            id: previewID.isEmpty ? changes.map(\.id).joined(separator: "|") : previewID,
            status: object.stringValue(for: "status") ?? "",
            dryRun: object.boolValue(for: "dry_run") ?? true,
            message: object.stringValue(for: "message") ?? "",
            previewID: previewID,
            changes: changes,
            safetyBuckets: Self.safetyBuckets(from: object["safety_buckets"]),
            errors: Self.errorArray(from: object["errors"])
        )
    }

    private static func changeArray(from value: Any?) -> [CodemodPreviewChange] {
        guard let rows = value as? [[String: Any]] else { return [] }
        return rows.compactMap(CodemodPreviewChange.init(raw:))
    }

    private static func safetyBuckets(from value: Any?) -> [HarnDiagnosticSafety: Int] {
        guard let object = value as? [String: Any] else { return [:] }
        return object.reduce(into: [:]) { result, pair in
            guard let safety = HarnDiagnosticSafety(rawValue: pair.key),
                  let count = pair.value as? Int else {
                return
            }
            result[safety] = count
        }
    }

    private static func errorArray(from value: Any?) -> [CodemodPreviewError] {
        guard let rows = value as? [[String: Any]] else { return [] }
        return rows.compactMap(CodemodPreviewError.init(raw:))
    }
}

struct CodemodPreviewChange: Equatable, Identifiable {
    let id: String
    let path: String
    let ruleID: String
    let safety: HarnDiagnosticSafety
    let diff: String
    let changed: Bool
    let applied: Bool
    let idempotent: Bool

    var canApplyAfterReview: Bool {
        safety != .needsHuman
    }

    init?(raw: [String: Any]) {
        guard let path = raw.stringValue(for: "path"),
              let safety = raw.safetyValue(for: "safety"),
              let diff = raw.stringValue(for: "diff"),
              !path.isEmpty,
              !diff.isEmpty else {
            return nil
        }
        self.path = path
        self.ruleID = raw.stringValue(for: "rule_id") ?? "codemod"
        self.safety = safety
        self.diff = diff
        self.changed = raw.boolValue(for: "changed") ?? true
        self.applied = raw.boolValue(for: "applied") ?? false
        self.idempotent = raw.boolValue(for: "idempotent") ?? false
        self.id = Self.makeID(ruleID: self.ruleID, path: path, safety: safety, diff: diff)
    }

    private static func makeID(
        ruleID: String,
        path: String,
        safety: HarnDiagnosticSafety,
        diff: String
    ) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in diff.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "\(ruleID)::\(path)::\(safety.rawValue)::\(String(hash, radix: 16))"
    }
}

struct CodemodPreviewError: Equatable, Identifiable {
    let id: String
    let ruleID: String
    let message: String

    init?(raw: [String: Any]) {
        let ruleID = raw.stringValue(for: "rule_id") ?? "codemod"
        guard let message = raw.stringValue(for: "error"), !message.isEmpty else {
            return nil
        }
        self.ruleID = ruleID
        self.message = message
        self.id = "\(ruleID)::\(message)"
    }
}

struct CodemodBatchApplyResult: Equatable {
    var appliedPaths: Set<String> = []
    var appliedChangeIDs: Set<String> = []
    var failures: [CodemodBatchApplyFailure] = []

    var appliedCount: Int {
        appliedChangeIDs.count
    }
}

struct CodemodBatchApplyFailure: Equatable, Identifiable {
    let id: String
    let changeID: String
    let path: String
    let message: String

    init(change: CodemodPreviewChange, message: String) {
        self.changeID = change.id
        self.path = change.path
        self.message = message
        self.id = "\(change.id)::\(message)"
    }
}

enum CodemodBatchApplier {
    static func apply(
        changes: [CodemodPreviewChange],
        projectRoot: String,
        fileManager: FileManager = .default
    ) -> CodemodBatchApplyResult {
        var result = CodemodBatchApplyResult()
        for change in changes where change.canApplyAfterReview {
            do {
                let path = try resolvePath(change.path, projectRoot: projectRoot)
                let source = try String(contentsOfFile: path, encoding: .utf8)
                let edited = try UnifiedDiffApplier.apply(change.diff, to: source)
                if edited != source {
                    let directory = (path as NSString).deletingLastPathComponent
                    try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
                    try edited.write(toFile: path, atomically: true, encoding: .utf8)
                    result.appliedPaths.insert(path)
                }
                result.appliedChangeIDs.insert(change.id)
            } catch {
                result.failures.append(CodemodBatchApplyFailure(
                    change: change,
                    message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                ))
            }
        }
        return result
    }

    static func resolvePath(_ path: String, projectRoot: String) throws -> String {
        let trimmedRoot = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = trimmedRoot.isEmpty ? "" : (trimmedRoot as NSString).standardizingPath
        guard !root.isEmpty else {
            throw CodemodBatchApplyError.missingProjectRoot(path)
        }
        let resolved: String
        if (path as NSString).isAbsolutePath {
            resolved = (path as NSString).standardizingPath
        } else {
            resolved = ((root as NSString).appendingPathComponent(path) as NSString).standardizingPath
        }
        if !root.isEmpty, resolved != root, !resolved.hasPrefix(root + "/") {
            throw CodemodBatchApplyError.pathOutsideProject(path)
        }
        return resolved
    }
}

enum CodemodBatchApplyError: LocalizedError, Equatable {
    case missingProjectRoot(String)
    case pathOutsideProject(String)
    case malformedDiff(String)
    case patchMismatch(expected: String, actual: String, line: Int)

    var errorDescription: String? {
        switch self {
        case .missingProjectRoot(let path):
            return String(localized: "Cannot resolve relative codemod path without a project root: \(path)")
        case .pathOutsideProject(let path):
            return String(localized: "Codemod path is outside the project root: \(path)")
        case .malformedDiff(let message):
            return String(localized: "Malformed codemod diff: \(message)")
        case .patchMismatch(let expected, let actual, let line):
            let expectedText = expected.debugDescription
            let actualText = actual.debugDescription
            return String(localized: "Patch no longer matches line \(line): expected \(expectedText), found \(actualText)")
        }
    }
}

enum UnifiedDiffApplier {
    static func apply(_ diff: String, to source: String) throws -> String {
        let sourceDocument = LineDocument(source)
        let diffLines = diff.components(separatedBy: "\n")
        var output: [String] = []
        var sourceIndex = 0
        var index = 0
        var sawHunk = false

        while index < diffLines.count {
            let line = diffLines[index]
            guard line.hasPrefix("@@") else {
                index += 1
                continue
            }
            sawHunk = true
            let header = try HunkHeader(line)
            let targetIndex = max(header.oldStart - 1, 0)
            guard targetIndex >= sourceIndex, targetIndex <= sourceDocument.lines.count else {
                throw CodemodBatchApplyError.malformedDiff("hunk starts outside the source document")
            }
            output.append(contentsOf: sourceDocument.lines[sourceIndex..<targetIndex])
            sourceIndex = targetIndex
            index += 1

            while index < diffLines.count, !diffLines[index].hasPrefix("@@") {
                let hunkLine = diffLines[index]
                if hunkLine.isEmpty, index == diffLines.count - 1 {
                    index += 1
                    continue
                }
                try applyHunkLine(
                    hunkLine,
                    sourceLines: sourceDocument.lines,
                    sourceIndex: &sourceIndex,
                    output: &output
                )
                index += 1
            }
        }

        guard sawHunk else {
            throw CodemodBatchApplyError.malformedDiff("diff contains no hunks")
        }
        if sourceIndex < sourceDocument.lines.count {
            output.append(contentsOf: sourceDocument.lines[sourceIndex...])
        }
        return LineDocument.join(output, endsWithNewline: sourceDocument.endsWithNewline)
    }

    private static func applyHunkLine(
        _ line: String,
        sourceLines: [String],
        sourceIndex: inout Int,
        output: inout [String]
    ) throws {
        guard let marker = line.first else {
            throw CodemodBatchApplyError.malformedDiff("empty hunk line")
        }
        let text = String(line.dropFirst())
        switch marker {
        case " ":
            try expect(text, sourceLines: sourceLines, sourceIndex: sourceIndex)
            output.append(text)
            sourceIndex += 1
        case "-":
            try expect(text, sourceLines: sourceLines, sourceIndex: sourceIndex)
            sourceIndex += 1
        case "+":
            output.append(text)
        case "\\":
            return
        default:
            throw CodemodBatchApplyError.malformedDiff("unexpected hunk marker \(marker)")
        }
    }

    private static func expect(_ expected: String, sourceLines: [String], sourceIndex: Int) throws {
        let actual = sourceIndex < sourceLines.count ? sourceLines[sourceIndex] : ""
        guard sourceIndex < sourceLines.count, actual == expected else {
            throw CodemodBatchApplyError.patchMismatch(
                expected: expected,
                actual: actual,
                line: sourceIndex + 1
            )
        }
    }
}

private struct LineDocument {
    let lines: [String]
    let endsWithNewline: Bool

    init(_ text: String) {
        guard !text.isEmpty else {
            self.lines = []
            self.endsWithNewline = false
            return
        }
        var parts = text.components(separatedBy: "\n")
        self.endsWithNewline = text.hasSuffix("\n")
        if endsWithNewline {
            parts.removeLast()
        }
        self.lines = parts
    }

    static func join(_ lines: [String], endsWithNewline: Bool) -> String {
        let body = lines.joined(separator: "\n")
        return endsWithNewline ? body + "\n" : body
    }
}

private struct HunkHeader {
    let oldStart: Int

    init(_ line: String) throws {
        let parts = line.split(separator: " ")
        guard parts.count >= 3,
              parts[0] == "@@",
              let oldStart = Self.parseStart(parts[1], prefix: "-") else {
            throw CodemodBatchApplyError.malformedDiff("invalid hunk header \(line.debugDescription)")
        }
        self.oldStart = oldStart
    }

    private static func parseStart(_ field: Substring, prefix: Character) -> Int? {
        guard field.first == prefix else { return nil }
        let rangeText = field.dropFirst().split(separator: ",", maxSplits: 1).first
        return rangeText.flatMap { Int($0) }
    }
}

private extension ACPValue {
    var codemodJSONObject: [String: Any]? {
        if let object = jsonObject as? [String: Any] {
            return object
        }
        guard let stringValue,
              let data = stringValue.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }
}

private extension Dictionary where Key == String, Value == Any {
    func stringValue(for key: String) -> String? {
        self[key] as? String
    }

    func boolValue(for key: String) -> Bool? {
        self[key] as? Bool
    }

    func safetyValue(for key: String) -> HarnDiagnosticSafety? {
        guard let raw = stringValue(for: key) else { return nil }
        return HarnDiagnosticSafety(rawValue: raw)
    }
}
