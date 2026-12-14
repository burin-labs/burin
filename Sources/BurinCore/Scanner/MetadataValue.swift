//
//  MetadataValue.swift
//  BurinCore
//
//  Schema-free value type for metadata storage. Mirrors JSON types so it
//  round-trips losslessly through the sharded JSON persistence layer.
//  Bridges to/from HarnValue at the Harn builtin boundary.
//

import Foundation

/// A JSON-compatible value for schema-free metadata storage.
/// All metadata fields are stored as `[String: MetadataValue]` dicts within namespaces,
/// so new fields can be added from Harn pipelines without touching Swift structs.
public enum MetadataValue: Sendable, Equatable, Hashable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case list([MetadataValue])
    case dict([String: MetadataValue])
}

// MARK: - Typed accessors

public extension MetadataValue {
    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    var doubleValue: Double? {
        if case .double(let d) = self { return d }
        if case .int(let i) = self { return Double(i) }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var listValue: [MetadataValue]? {
        if case .list(let l) = self { return l }
        return nil
    }

    var dictValue: [String: MetadataValue]? {
        if case .dict(let d) = self { return d }
        return nil
    }

    /// Extract as [String] — common pattern for list-of-strings fields.
    var stringList: [String]? {
        listValue?.compactMap { $0.stringValue }
    }

    /// Extract as [String: String] — common pattern for scripts/mappings.
    var stringDict: [String: String]? {
        guard let d = dictValue else { return nil }
        var result: [String: String] = [:]
        for (k, v) in d {
            if let s = v.stringValue { result[k] = s }
        }
        return result
    }

    /// Truthy check (matches Harn semantics: non-nil, non-empty, non-false, non-zero).
    var isTruthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .double(let d): return d != 0
        case .string(let s): return !s.isEmpty
        case .list(let l): return !l.isEmpty
        case .dict(let d): return !d.isEmpty
        }
    }
}

// MARK: - ExpressibleBy literals

extension MetadataValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension MetadataValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension MetadataValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension MetadataValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

// MARK: - Codable (custom JSON encoding)

extension MetadataValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
            return
        }
        if let b = try? container.decode(Bool.self) {
            self = .bool(b)
            return
        }
        if let i = try? container.decode(Int.self) {
            self = .int(i)
            return
        }
        if let d = try? container.decode(Double.self) {
            self = .double(d)
            return
        }
        if let s = try? container.decode(String.self) {
            self = .string(s)
            return
        }
        if let list = try? container.decode([MetadataValue].self) {
            self = .list(list)
            return
        }
        if let dict = try? container.decode([String: MetadataValue].self) {
            self = .dict(dict)
            return
        }
        self = .null
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .bool(let b): try container.encode(b)
        case .null: try container.encodeNil()
        case .list(let l): try container.encode(l)
        case .dict(let d): try container.encode(d)
        }
    }
}

// MARK: - HarnValue conversion

public extension MetadataValue {
    /// Convert from HarnValue (Harn runtime) to MetadataValue (storage).
    /// Closures and task handles are not storable — they become null.
    init(from harnValue: HarnValue) {
        switch harnValue {
        case .string(let s): self = .string(s)
        case .int(let i): self = .int(i)
        case .float(let d): self = .double(d)
        case .bool(let b): self = .bool(b)
        case .nilValue: self = .null
        case .list(let items): self = .list(items.map { MetadataValue(from: $0) })
        case .dict(let map): self = .dict(map.mapValues { MetadataValue(from: $0) })
        }
    }

    /// Convert to HarnValue (for Harn runtime consumption).
    var asHarnValue: HarnValue {
        switch self {
        case .string(let s): return .string(s)
        case .int(let i): return .int(i)
        case .double(let d): return .float(d)
        case .bool(let b): return .bool(b)
        case .null: return .nilValue
        case .list(let items): return .list(items.map { $0.asHarnValue })
        case .dict(let map): return .dict(map.mapValues { $0.asHarnValue })
        }
    }
}

// MARK: - ACPValue conversion

public extension MetadataValue {
    /// Convert from ACPValue (ACP protocol) to MetadataValue (storage).
    init(from acpValue: ACPValue) {
        switch acpValue {
        case .string(let s): self = .string(s)
        case .int(let i): self = .int(i)
        case .double(let d): self = .double(d)
        case .bool(let b): self = .bool(b)
        case .null: self = .null
        case .array(let items): self = .list(items.map { MetadataValue(from: $0) })
        case .object(let map): self = .dict(map.mapValues { MetadataValue(from: $0) })
        }
    }

    /// Convert to ACPValue (for ACP protocol consumption).
    var asACPValue: ACPValue {
        switch self {
        case .string(let s): return .string(s)
        case .int(let i): return .int(i)
        case .double(let d): return .double(d)
        case .bool(let b): return .bool(b)
        case .null: return .null
        case .list(let items): return .array(items.map { $0.asACPValue })
        case .dict(let map): return .object(map.mapValues { $0.asACPValue })
        }
    }
}

// MARK: - Convenience builders

public extension MetadataValue {
    /// Build from [String: Any] (JSON-compatible dict). Used by enrichment prompts.
    static func from(jsonDict: [String: Any]) -> MetadataValue {
        .dict(jsonDict.compactMapValues { fromAny($0) })
    }

    /// Build from Any (JSON-compatible value).
    static func fromAny(_ value: Any) -> MetadataValue? {
        switch value {
        case let s as String: return .string(s)
        case let i as Int: return .int(i)
        case let d as Double: return .double(d)
        case let b as Bool: return .bool(b)
        case let arr as [Any]: return .list(arr.compactMap { fromAny($0) })
        case let dict as [String: Any]: return .dict(dict.compactMapValues { fromAny($0) })
        default: return nil
        }
    }
}

// MARK: - Namespace constants

/// Well-known metadata namespaces. Harn pipelines can define additional namespaces freely.
public enum MetadataNamespace {
    /// Test infrastructure: command, framework, filter template, function template, mock library
    public static let test = "test"
    /// Import and naming conventions
    public static let conventions = "conventions"
    /// Directory classification: isTestDir, entryPoints, frameworks, scripts
    public static let classification = "classification"
    /// LLM-enriched insights such as patterns, anti-patterns, and API endpoints
    public static let enrichment = "enrichment"
    /// Codebase conventions: error handling, code patterns, available helpers
    public static let codebase = "codebase"
    /// Test output parsing patterns
    public static let parsing = "parsing"
    /// Type information from AST
    public static let types = "types"
    /// Ground-truth facts from deterministic extraction (imports, signatures, deps)
    public static let facts = "facts"
    /// Churn-scoped, code-index-grounded fact blocks. Default-off overlay.
    public static let churnGroundedFacts = "churn_grounded_facts"
    /// Repository/workspace topology: project roots, hierarchy, markers, languages
    public static let topology = "topology"
    /// Validated local toolchain suggestions discovered during project intake
    public static let toolchain = "toolchain"
    /// Incremental maintenance bookkeeping for refresh and librarian lanes
    public static let maintenance = "maintenance"
}
