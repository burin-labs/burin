//
//  RuleToolResult.swift
//  BurinCore
//
//  Parsed presentation model for Harn rule-engine scan/codemod tool results.
//  The Harn tool owns execution and gating; this type only normalizes the
//  structured result so transcript surfaces can render tables, diffs, and
//  safety state without knowing every Harn payload detail.
//

import Foundation

public enum RuleToolResult: Sendable, Equatable {
    case scan(RuleScanResult)
    case codemod(RuleCodemodResult)

    public static func parse(toolName: String, output: ACPValue?) -> RuleToolResult? {
        guard let object = outputObject(output) else { return nil }
        switch ToolPresentation.canonicalName(toolName) {
        case "scan_workspace":
            return .scan(RuleScanResult(object: object))
        case "run_codemod":
            return .codemod(RuleCodemodResult(object: object))
        default:
            return nil
        }
    }

    private static func outputObject(_ output: ACPValue?) -> [String: ACPValue]? {
        if let object = output?.objectValue { return object }
        guard let text = output?.stringValue,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              let value = ACPValue(jsonObject: json) else {
            return nil
        }
        return value.objectValue
    }
}

public struct RuleScanResult: Sendable, Equatable {
    public let ok: Bool
    public let status: String
    public let message: String
    public let summary: [RuleDisplayField]
    public let matches: [RuleScanMatch]
    public let dataTables: [RuleDataTable]
    public let safetyBuckets: [RuleSafetyBucket]
    public let errors: [RuleToolIssue]

    init(object: [String: ACPValue]) {
        self.ok = object["ok"]?.boolValue ?? false
        self.status = object["status"]?.stringValue ?? ""
        self.message = object["message"]?.stringValue ?? ""
        self.summary = RuleToolResultParser.fields(from: object["summary"]?.objectValue)
        self.matches = (object["matches"]?.arrayValue ?? []).compactMap(RuleScanMatch.init(value:))
        self.dataTables = (object["data_tables"]?.arrayValue ?? []).compactMap(RuleDataTable.init(value:))
        self.safetyBuckets = RuleSafetyBucket.buckets(from: object["safety_buckets"]?.objectValue)
        self.errors = RuleToolIssue.issues(from: object["errors"]?.arrayValue)
    }
}

public struct RuleCodemodResult: Sendable, Equatable {
    public let ok: Bool
    public let status: String
    public let message: String
    public let dryRun: Bool
    public let summary: [RuleDisplayField]
    public let previewID: String
    public let expectedPreviewID: String
    public let suppliedPreviewID: String
    public let diffs: [RuleCodemodDiff]
    public let blockedSafety: [RuleCodemodDiff]
    public let safetyBuckets: [RuleSafetyBucket]
    public let errors: [RuleToolIssue]

    init(object: [String: ACPValue]) {
        self.ok = object["ok"]?.boolValue ?? false
        self.status = object["status"]?.stringValue ?? ""
        self.message = object["message"]?.stringValue ?? ""
        self.dryRun = object["dry_run"]?.boolValue ?? false
        self.summary = RuleToolResultParser.fields(from: object["summary"]?.objectValue)
        self.previewID = object["preview_id"]?.stringValue ?? ""
        self.expectedPreviewID = object["expected_preview_id"]?.stringValue ?? ""
        self.suppliedPreviewID = object["supplied_preview_id"]?.stringValue ?? ""
        self.diffs = RuleCodemodDiff.diffs(from: object["diffs"]?.arrayValue)
        self.blockedSafety = RuleCodemodDiff.diffs(from: object["blocked_safety"]?.arrayValue)
        self.safetyBuckets = RuleSafetyBucket.buckets(from: object["safety_buckets"]?.objectValue)
        self.errors = RuleToolIssue.issues(from: object["errors"]?.arrayValue)
    }

    public var canRequestApply: Bool {
        dryRun
            && status == "dry_run"
            && !previewID.isEmpty
            && !diffs.isEmpty
            && blockedSafety.isEmpty
            && diffs.allSatisfy { RuleToolSafety.allowsDirectApply($0.safety) }
    }

    public func applyArguments(from rawInput: ACPValue?) -> ACPValue? {
        guard canRequestApply,
              var object = rawInput?.objectValue else {
            return nil
        }
        object["dry_run"] = .bool(false)
        object["preview_id"] = .string(previewID)
        return .object(object)
    }

    public func applyArgumentsJSONString(from rawInput: ACPValue?) -> String? {
        guard let arguments = applyArguments(from: rawInput),
              let jsonObject = arguments.jsonObject,
              JSONSerialization.isValidJSONObject(jsonObject),
              let data = try? JSONSerialization.data(
                withJSONObject: jsonObject,
                options: [.prettyPrinted, .sortedKeys]
              ) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

public struct RuleDisplayField: Sendable, Equatable, Identifiable {
    public let key: String
    public let value: String

    public var id: String { key }

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public struct RuleScanMatch: Sendable, Equatable, Identifiable {
    public let id: String
    public let path: String
    public let location: String
    public let text: String
    public let ruleID: String
    public let captures: [RuleDisplayField]

    init?(value: ACPValue) {
        guard let object = value.objectValue else { return nil }
        self.path = object["path"]?.stringValue ?? ""
        self.location = object["location"]?.stringValue ?? ""
        self.text = object["text"]?.stringValue ?? ""
        self.ruleID = object["rule_id"]?.stringValue ?? ""
        self.captures = RuleToolResultParser.fields(from: object["captures"]?.objectValue)
        self.id = [ruleID, path, location, text].joined(separator: "\u{1f}")
    }
}

public struct RuleDataTable: Sendable, Equatable, Identifiable {
    public let id: String
    public let ruleID: String
    public let summary: [RuleDisplayField]
    public let columns: [String]
    public let rows: [RuleDataRow]

    init?(value: ACPValue) {
        guard let object = value.objectValue else { return nil }
        self.ruleID = object["rule_id"]?.stringValue ?? ""
        self.summary = RuleToolResultParser.fields(from: object["summary"]?.objectValue)
        let rowValues = object["rows"]?.arrayValue
            ?? object["data"]?.arrayValue
            ?? object["items"]?.arrayValue
            ?? []
        let rows = rowValues.compactMap(RuleDataRow.init(value:))
        self.rows = rows
        let declared = (object["columns"]?.arrayValue ?? []).compactMap(\.stringValue)
        self.columns = declared.isEmpty
            ? RuleToolResultParser.columns(from: rows)
            : declared
        self.id = [ruleID, String(rows.count), columns.joined(separator: ",")].joined(separator: "\u{1f}")
    }
}

public struct RuleDataRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let values: [String: String]

    init?(value: ACPValue) {
        guard let object = value.objectValue else { return nil }
        self.values = object.mapValues(RuleToolResultParser.displayValue)
        self.id = values.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\u{1f}")
    }
}

public struct RuleCodemodDiff: Sendable, Equatable, Identifiable {
    public let id: String
    public let path: String
    public let ruleID: String
    public let safety: String
    public let diff: String
    public let changed: Bool
    public let applied: Bool
    public let idempotent: Bool

    static func diffs(from values: [ACPValue]?) -> [RuleCodemodDiff] {
        (values ?? []).enumerated().compactMap { index, value in
            RuleCodemodDiff(value: value, index: index)
        }
    }

    init?(value: ACPValue, index: Int) {
        guard let object = value.objectValue else { return nil }
        self.path = object["path"]?.stringValue ?? ""
        self.ruleID = object["rule_id"]?.stringValue ?? ""
        self.safety = RuleToolSafety.normalized(object["safety"]?.stringValue ?? "")
        self.diff = object["diff"]?.stringValue ?? ""
        self.changed = object["changed"]?.boolValue ?? false
        self.applied = object["applied"]?.boolValue ?? false
        self.idempotent = object["idempotent"]?.boolValue ?? false
        self.id = [String(index), ruleID, path, safety].joined(separator: "\u{1f}")
    }
}

public struct RuleSafetyBucket: Sendable, Equatable, Identifiable {
    public let safety: String
    public let count: Int

    public var id: String { safety }

    static func buckets(from object: [String: ACPValue]?) -> [RuleSafetyBucket] {
        (object ?? [:])
            .map { key, value in
                RuleSafetyBucket(
                    safety: RuleToolSafety.normalized(key),
                    count: value.intValue ?? 0
                )
            }
            .sorted { lhs, rhs in
                let left = RuleToolSafety.sortIndex(lhs.safety)
                let right = RuleToolSafety.sortIndex(rhs.safety)
                if left == right { return lhs.safety < rhs.safety }
                return left < right
            }
    }
}

public struct RuleToolIssue: Sendable, Equatable, Identifiable {
    public let id: String
    public let ruleID: String
    public let message: String

    static func issues(from values: [ACPValue]?) -> [RuleToolIssue] {
        (values ?? []).enumerated().compactMap { index, value in
            guard let object = value.objectValue else {
                let message = value.displayString
                return message.isEmpty
                    ? nil
                    : RuleToolIssue(id: String(index), ruleID: "", message: message)
            }
            let ruleID = object["rule_id"]?.stringValue ?? ""
            let message = object["error"]?.stringValue
                ?? object["message"]?.stringValue
                ?? value.displayString
            return RuleToolIssue(id: "\(index)-\(ruleID)-\(message)", ruleID: ruleID, message: message)
        }
    }
}

public enum RuleToolSafety {
    public static func normalized(_ raw: String) -> String {
        let compact = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        switch compact.lowercased() {
        case "formatonly":
            return "format-only"
        case "behaviorpreserving":
            return "behavior-preserving"
        case "scopelocal":
            return "scope-local"
        case "surfacechanging":
            return "surface-changing"
        case "capabilitychanging":
            return "capability-changing"
        case "needshuman":
            return "needs-human"
        default:
            return compact.lowercased()
        }
    }

    public static func allowsDirectApply(_ safety: String) -> Bool {
        switch normalized(safety) {
        case "format-only", "behavior-preserving":
            return true
        default:
            return false
        }
    }

    public static func sortIndex(_ safety: String) -> Int {
        switch normalized(safety) {
        case "format-only": return 0
        case "behavior-preserving": return 1
        case "scope-local": return 2
        case "surface-changing": return 3
        case "capability-changing": return 4
        case "needs-human": return 5
        default: return 99
        }
    }
}

private enum RuleToolResultParser {
    static func fields(from object: [String: ACPValue]?) -> [RuleDisplayField] {
        (object ?? [:])
            .map { RuleDisplayField(key: $0.key, value: displayValue($0.value)) }
            .sorted { lhs, rhs in
                let left = summarySortIndex(lhs.key)
                let right = summarySortIndex(rhs.key)
                if left == right { return lhs.key < rhs.key }
                return left < right
            }
    }

    static func columns(from rows: [RuleDataRow]) -> [String] {
        var seen = Set<String>()
        var columns: [String] = []
        for row in rows {
            for key in row.values.keys.sorted() where !seen.contains(key) {
                seen.insert(key)
                columns.append(key)
            }
        }
        return columns
    }

    static func displayValue(_ value: ACPValue) -> String {
        switch value {
        case .string(let string):
            return string
        case .bool(let bool):
            return bool ? "true" : "false"
        case .int(let int):
            return "\(int)"
        case .double(let double):
            return "\(double)"
        case .null:
            return ""
        case .array, .object:
            return value.displayString
        }
    }

    private static func summarySortIndex(_ key: String) -> Int {
        switch key {
        case "matches", "changed", "applied": return 0
        case "files": return 1
        case "rules": return 2
        case "shown_matches": return 3
        case "hidden_matches": return 4
        case "truncated": return 5
        default: return 99
        }
    }
}
