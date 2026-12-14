//
//  HarnValue.swift
//  BurinCore
//
//  Runtime value types and errors for the Harn pipeline system.
//  Used by host callbacks and the JSON-RPC bridge.
//

import Foundation

// MARK: - Values

/// Runtime values used by Harn host callbacks and the bridge.
public enum HarnValue: CustomStringConvertible, Sendable {
    case string(String)
    case int(Int)
    case float(Double)
    case bool(Bool)
    case nilValue
    case list([HarnValue])
    case dict([String: HarnValue])

    public var description: String {
        switch self {
        case .string(let s): return s
        case .int(let n): return "\(n)"
        case .float(let n): return "\(n)"
        case .bool(let b): return b ? "true" : "false"
        case .nilValue: return "nil"
        case .list(let items): return "[\(items.map(\.description).joined(separator: ", "))]"
        case .dict(let map): return "{\(map.map { "\($0.key): \($0.value)" }.joined(separator: ", "))}"
        }
    }

    public var isTruthy: Bool {
        switch self {
        case .bool(let b): return b
        case .nilValue: return false
        case .int(let n): return n != 0
        case .string(let s): return !s.isEmpty
        case .list(let items): return !items.isEmpty
        case .dict(let map): return !map.isEmpty
        case .float(let n): return n != 0
        }
    }

    public var asString: String {
        if case .string(let s) = self { return s }
        return description
    }

    public var asInt: Int? {
        if case .int(let n) = self { return n }
        return nil
    }

    public var asBool: Bool {
        isTruthy
    }

    public var asList: [HarnValue]? {
        if case .list(let items) = self { return items }
        return nil
    }

    public var asDict: [String: HarnValue]? {
        if case .dict(let map) = self { return map }
        return nil
    }
}

// MARK: - Equatable

extension HarnValue: Equatable {
    public static func == (lhs: HarnValue, rhs: HarnValue) -> Bool {
        switch (lhs, rhs) {
        case (.string(let a), .string(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.float(let a), .float(let b)): return a == b
        case (.bool(let a), .bool(let b)): return a == b
        case (.nilValue, .nilValue): return true
        case (.list(let a), .list(let b)): return a == b
        case (.dict(let a), .dict(let b)): return a == b
        default: return false
        }
    }
}

// MARK: - Runtime errors

public enum HarnRuntimeError: Error, LocalizedError {
    case undefinedBuiltin(String)
    case assertionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .undefinedBuiltin(let name): return "Undefined builtin: \(name)"
        case .assertionFailed(let msg): return "Assertion failed: \(msg)"
        }
    }
}
