//
//  HarnHostServer+UnifiedDispatch.swift
//  BurinCore
//
//  Public dispatch entry point used by both the agent loop (via
//  `attach(to: vmBridge)` → `host_call` → `handleHostInvoke`) and the
//  DAP debug path (via `harnHostCall` reverse requests routed through
//  `HarnDebugSession`). Single source of truth for capability handling.
//
//  Returning a JSON-shaped `[String: Any]?` lets the caller put the
//  result straight into a DAP response body, an ACP value, or any other
//  serialization without re-converting through ACPValue.
//

import Foundation

extension HarnHostServer {

    /// Dispatch a `host_call` op originating from any embedder (debug
    /// adapter, agent loop, future TUI). Returns the ACPValue result
    /// converted to JSON-friendly Swift types so callers can hand it to
    /// `JSONSerialization` directly.
    ///
    /// Throws when:
    /// - the capability/operation is not registered (cleanly surfaced as
    ///   `HarnVMError.hostCapabilityUnavailable`),
    /// - the underlying handler throws.
    public func dispatchHostCall(
        capability: String,
        operation: String,
        params: [String: Any]
    ) async throws -> Any? {
        let acpParams = ACPValue.object(params.mapValues { Self.anyToACP($0) })
        guard hostOperationExists(capability: capability, op: operation) else {
            throw HarnVMError.hostCapabilityUnavailable("\(capability).\(operation)")
        }
        let result = try await handleHostInvoke(
            capability: capability,
            op: operation,
            params: acpParams
        )
        return Self.acpToAny(result)
    }

    private static func anyToACP(_ value: Any) -> ACPValue {
        switch value {
        case is NSNull:
            return .null
        case let num as NSNumber:
            // Distinguish bool-shaped NSNumber from numeric NSNumber.
            // JSONSerialization bridges 0/1 NSNumbers as Bool under `as? Bool`
            // on Linux, so numeric disambiguation must happen before any
            // Swift scalar casts.
            #if canImport(Darwin)
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            if CFNumberIsFloatType(num) {
                return .double(num.doubleValue)
            }
            return .int(num.intValue)
            #else
            let objcType = String(cString: num.objCType)
            if objcType == "c" || objcType == "B" {
                return .bool(num.boolValue)
            }
            if objcType == "d" || objcType == "f" {
                return .double(num.doubleValue)
            }
            return .int(num.intValue)
            #endif
        case let str as String:
            return .string(str)
        case let arr as [Any]:
            return .array(arr.map { anyToACP($0) })
        case let dict as [String: Any]:
            return .object(dict.mapValues { anyToACP($0) })
        default:
            return .string(String(describing: value))
        }
    }

    private static func acpToAny(_ value: ACPValue) -> Any? {
        switch value {
        case .null: return nil
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let arr): return arr.compactMap { acpToAny($0) }
        case .object(let obj):
            var out: [String: Any] = [:]
            for (key, value) in obj {
                if let any = acpToAny(value) {
                    out[key] = any
                }
            }
            return out
        }
    }
}
