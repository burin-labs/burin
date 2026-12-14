//
//  HarnValue+RPC.swift
//  BurinCore
//
//  Bidirectional conversion between HarnValue (interpreter runtime)
//  and ACPValue (JSON-RPC wire format) for the Rust VM bridge.
//

import Foundation

// MARK: - HarnValue ↔ ACPValue

extension HarnValue {

    /// Convert to JSON-RPC wire value for sending to Rust VM.
    public func toACPValue() -> ACPValue {
        switch self {
        case .string(let s): return .string(s)
        case .int(let n): return .int(n)
        case .float(let d): return .double(d)
        case .bool(let b): return .bool(b)
        case .nilValue: return .null
        case .list(let items): return .array(items.map { $0.toACPValue() })
        case .dict(let map): return .object(map.mapValues { $0.toACPValue() })
        }
    }

    /// Parse from JSON-RPC wire value received from Rust VM.
    public static func fromACPValue(_ value: ACPValue) -> HarnValue {
        switch value {
        case .string(let s): return .string(s)
        case .int(let i): return .int(i)
        case .double(let d): return .float(d)
        case .bool(let b): return .bool(b)
        case .null: return .nilValue
        case .array(let items): return .list(items.map { fromACPValue($0) })
        case .object(let map): return .dict(map.mapValues { fromACPValue($0) })
        }
    }
}
