//
//  HarnValue+Codable.swift
//  BurinCore
//
//  JSON Codable conformance for HarnValue, used by PersonaManifest fixture
//  payloads (and any other JSON-shaped Harn input that travels through the
//  IDE). The mapping is direct: string/int/float/bool/null/list/dict map
//  one-to-one with JSON.
//

import Foundation

extension HarnValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .nilValue
            return
        }
        if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
            return
        }
        if let int = try? container.decode(Int.self) {
            self = .int(int)
            return
        }
        if let double = try? container.decode(Double.self) {
            self = .float(double)
            return
        }
        if let string = try? container.decode(String.self) {
            self = .string(string)
            return
        }
        if let list = try? container.decode([HarnValue].self) {
            self = .list(list)
            return
        }
        if let dict = try? container.decode([String: HarnValue].self) {
            self = .dict(dict)
            return
        }
        throw DecodingError.typeMismatch(
            HarnValue.self,
            DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "HarnValue did not match any of string/int/float/bool/null/list/dict"
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .nilValue:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let n):
            try container.encode(n)
        case .float(let n):
            try container.encode(n)
        case .string(let s):
            try container.encode(s)
        case .list(let items):
            try container.encode(items)
        case .dict(let map):
            try container.encode(map)
        }
    }
}
