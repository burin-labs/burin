//
//  ACPValue+JSONObject.swift
//  BurinCore
//
//  Single shared helper for turning an `ACPValue` tree into a
//  `JSONSerialization`-compatible value graph (`NSNull`, `Bool`,
//  `Int`, `Double`, `String`, `[Any]`, `[String: Any]`). Used as the
//  bridge step before `JSONDecoder.decode(_:from:)` in the decoder
//  patterns that mirror Harn-side Codable structs onto session/update
//  envelopes — handoff artifacts, channel emit / match receipts,
//  drain decisions, etc.
//
//  Before this consolidation each consumer carried its own private
//  copy of the same switch (issue #1068).
//
//  Explicit null children remain NSNull in arrays and objects.
//

import Foundation

extension ACPValue {
    public var jsonObject: Any? {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .string(let value): return value
        case .array(let values): return values.compactMap(\.jsonObject)
        case .object(let values): return values.compactMapValues(\.jsonObject)
        }
    }
}
