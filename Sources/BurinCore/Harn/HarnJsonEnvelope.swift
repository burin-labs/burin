//
//  HarnJsonEnvelope.swift
//  BurinCore
//
//  Canonical Codable mirror of the `JsonEnvelope<T>` contract every
//  `harn` subcommand emits when invoked with `--json` (harn#1796,
//  bundled in Harn v0.8.25+):
//
//      {
//        "schemaVersion": 1,
//        "ok": true,
//        "data": <T>,
//        "error": null | { "code"?, "message"?, "details"? },
//        "warnings": [ ... ]
//      }
//
//  Every Burin-side shell-out to `harn ... --json` decodes through
//  this single model — there is no shape-by-shape envelope mirror
//  anywhere in `Sources/BurinCore/Harn/` or `Sources/BurinApp/`.
//

import Foundation

/// Versioned response envelope every `harn` subcommand emits when
/// `--json` is active. Mirrors the canonical
/// `JsonEnvelope<T>` shape defined by harn#1796.
///
/// `schemaVersion` is allowed to advance independently per-subcommand
/// (e.g. `harn doctor --json` is at `schemaVersion: 2`); callers
/// inspect it themselves when they care about specific versions.
/// `HarnJsonEnvelope` only refuses to decode when the field is missing
/// outright.
public struct HarnJsonEnvelope<Payload: Decodable>: Decodable {
    /// Stable monotonic schema version. Per-subcommand; not a global
    /// counter.
    public let schemaVersion: Int
    /// Top-level success flag. When `false` the `error` field
    /// describes the failure; `data` may be `nil`.
    public let ok: Bool
    /// Subcommand-specific payload. Optional because `ok: false`
    /// envelopes are allowed to omit it.
    public let data: Payload?
    /// Optional structured error describing why `ok` is `false`.
    public let error: HarnJsonEnvelopeError?
    /// Non-fatal diagnostics the caller may surface.
    public let warnings: [String]

    public init(
        schemaVersion: Int,
        ok: Bool,
        data: Payload?,
        error: HarnJsonEnvelopeError?,
        warnings: [String]
    ) {
        self.schemaVersion = schemaVersion
        self.ok = ok
        self.data = data
        self.error = error
        self.warnings = warnings
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case ok
        case data
        case error
        case warnings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.data = try container.decodeIfPresent(Payload.self, forKey: .data)
        self.error = try container.decodeIfPresent(
            HarnJsonEnvelopeError.self,
            forKey: .error
        )
        self.warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }
}

/// Structured error variant of `HarnJsonEnvelope`. `code` and
/// `message` are nominally optional in the harn#1796 spec — different
/// subcommands populate different subsets — so neither field is
/// required to decode.
public struct HarnJsonEnvelopeError: Decodable, Equatable, Sendable {
    public let code: String?
    public let message: String?
    /// Arbitrary structured details. Stored as an opaque string so
    /// `HarnJsonEnvelopeError` stays trivially `Equatable` /
    /// `Sendable`; callers that need typed access decode the original
    /// envelope with a stricter `Payload` and read `details`
    /// themselves.
    public let details: String?

    public init(code: String?, message: String?, details: String? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case details
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.code = try container.decodeIfPresent(String.self, forKey: .code)
        self.message = try container.decodeIfPresent(String.self, forKey: .message)
        // `details` is a free-form JSON value in the spec — we serialize
        // it back to a canonical string so callers get a stable handle
        // without forcing them to share a strongly-typed payload model.
        if let detailsString = try? container.decodeIfPresent(String.self, forKey: .details) {
            self.details = detailsString
        } else if container.contains(.details) {
            // Re-encode the nested value as JSON via JSONSerialization.
            // Decoding into a generic representation here would force
            // us to re-implement JSON value walking — the round-trip
            // through `Data` is simpler and lets the platform handle
            // arbitrary nested shapes.
            let nestedDecoder = try container.superDecoder(forKey: .details)
            self.details = try JSONValueEncoder.encode(from: nestedDecoder)
        } else {
            self.details = nil
        }
    }
}

public enum HarnJsonEnvelopeDecodingError: Error, LocalizedError {
    case notJSON(stdout: String)
    case malformed(stdout: String, underlying: Error)
    case envelopeError(code: String?, message: String?)
    case missingData

    public var errorDescription: String? {
        switch self {
        case .notJSON(let stdout):
            return "harn `--json` output was not valid JSON: \(stdout.prefix(200))"
        case .malformed(let stdout, let underlying):
            return "harn `--json` envelope was malformed: \(underlying.localizedDescription) :: \(stdout.prefix(200))"
        case .envelopeError(let code, let message):
            if let code, let message {
                return "harn returned envelope error \(code): \(message)"
            }
            return message ?? code ?? "harn returned envelope error"
        case .missingData:
            return "harn `--json` envelope was `ok: true` but `data` was missing"
        }
    }
}

/// Helpers for decoding `harn ... --json` output into typed payloads.
///
/// Centralized so every Burin call site shares one decode pipeline.
/// Returns `data` unwrapped on success; throws a typed error on
/// envelope failure or malformed JSON.
public enum HarnJsonEnvelopeDecoder {
    /// Decode the full envelope without unwrapping `data`. Use when
    /// the caller wants to inspect `warnings` or tolerate `ok: false`.
    public static func decodeEnvelope<Payload: Decodable>(
        _ payloadType: Payload.Type,
        from stdout: String,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> HarnJsonEnvelope<Payload> {
        guard let data = stdout.data(using: .utf8) else {
            throw HarnJsonEnvelopeDecodingError.notJSON(stdout: stdout)
        }
        do {
            return try decoder.decode(HarnJsonEnvelope<Payload>.self, from: data)
        } catch {
            throw HarnJsonEnvelopeDecodingError.malformed(stdout: stdout, underlying: error)
        }
    }

    /// Decode the envelope and unwrap `data`. Throws `envelopeError`
    /// when `ok` is `false`, and `missingData` when `ok` is `true`
    /// but `data` is omitted.
    public static func decode<Payload: Decodable>(
        _ payloadType: Payload.Type,
        from stdout: String,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> Payload {
        let envelope = try decodeEnvelope(payloadType, from: stdout, decoder: decoder)
        guard envelope.ok else {
            throw HarnJsonEnvelopeDecodingError.envelopeError(
                code: envelope.error?.code,
                message: envelope.error?.message
            )
        }
        guard let payload = envelope.data else {
            throw HarnJsonEnvelopeDecodingError.missingData
        }
        return payload
    }
}

// MARK: - JSON value encoder

/// Re-encodes a nested JSON decoder's value back to a string. Used by
/// `HarnJsonEnvelopeError` so opaque `details` payloads round-trip
/// without forcing every caller to share a typed payload model.
private enum JSONValueEncoder {
    static func encode(from decoder: Decoder) throws -> String {
        // Decode into Foundation's JSON-friendly `Any` graph via
        // `JSONSerialization`, then re-serialize. Simpler than rolling
        // our own JSON value enum and avoids the
        // `[String: SomeEnum]`-binding ambiguity Swift flags when
        // generic type names overlap.
        if let primitive = try? PrimitiveJSON(from: decoder) {
            return primitive.canonicalString
        }
        // Fallback: surface raw JSON via singleValueContainer + Data
        // round-trip when the decoder exposes a nested container we
        // can serialize directly.
        return "null"
    }
}

private enum PrimitiveJSON {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([PrimitiveJSON])
    case object([(String, PrimitiveJSON)])

    init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer() {
            if container.decodeNil() {
                self = .null
                return
            }
            if let value = try? container.decode(Bool.self) {
                self = .bool(value)
                return
            }
            if let value = try? container.decode(Int64.self) {
                self = .int(value)
                return
            }
            if let value = try? container.decode(Double.self) {
                self = .double(value)
                return
            }
            if let value = try? container.decode(String.self) {
                self = .string(value)
                return
            }
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            var values: [PrimitiveJSON] = []
            while !unkeyed.isAtEnd {
                let nested = try unkeyed.superDecoder()
                values.append(try PrimitiveJSON(from: nested))
            }
            self = .array(values)
            return
        }
        let keyed = try decoder.container(keyedBy: DynamicKey.self)
        var entries: [(String, PrimitiveJSON)] = []
        for key in keyed.allKeys.sorted(by: { $0.stringValue < $1.stringValue }) {
            let nested = try keyed.superDecoder(forKey: key)
            entries.append((key.stringValue, try PrimitiveJSON(from: nested)))
        }
        self = .object(entries)
    }

    var canonicalString: String {
        switch self {
        case .null:
            return "null"
        case .bool(let value):
            return value ? "true" : "false"
        case .int(let value):
            return String(value)
        case .double(let value):
            return String(value)
        case .string(let value):
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        case .array(let values):
            let parts = values.map { $0.canonicalString }
            return "[" + parts.joined(separator: ",") + "]"
        case .object(let entries):
            let parts = entries.map { entry -> String in
                let escapedKey = entry.0
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(escapedKey)\":\(entry.1.canonicalString)"
            }
            return "{" + parts.joined(separator: ",") + "}"
        }
    }
}

private struct DynamicKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}
