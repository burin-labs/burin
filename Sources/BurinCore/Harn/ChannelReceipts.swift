//
//  ChannelReceipts.swift
//  BurinCore
//
//  Canonical wire shape for `ChannelEmitReceipt` / `ChannelMatchReceipt`
//  (Harn `harn#1870` channels epic). When the IDE eventually renders
//  channel emits / matches in the transcript (issue #962), these are
//  the typed envelopes the renderer decodes from the JSON arms of
//  whichever transport surfaces them (session/update under
//  `sessionUpdate == "channel_emit_receipt"` / `"channel_match_receipt"`
//  once CH-06 lands on the wire; durable replay via lifecycle audit
//  today).
//
//  Field set mirrors the Rust structs in
//  `harn-vm/src/channels.rs::ChannelEmitReceipt` /
//  `ChannelMatchReceipt` one-for-one. Wire keys are snake_case to
//  match Harn's serde output; Swift call sites use the conventional
//  camelCase property names via `CodingKeys`.
//

import Foundation

// MARK: - Signed timestamps

/// Signed timestamp envelope that stamps every channel emit / match
/// (issue #960 cites the same shape for drain decisions). The IDE
/// renders `value` and surfaces `signature` to the inspector for
/// forensics.
public struct ChannelSignedTimestamp: Codable, Equatable, Sendable {
    /// ISO-8601 UTC timestamp.
    public var value: String
    /// Detached signature over `value`. `nil` when the cluster is
    /// running unsigned (local dev, CI, etc.).
    public var signature: String?
    /// Identifier of the signing key used. `nil` when `signature` is
    /// `nil`.
    public var keyId: String?

    public init(value: String, signature: String? = nil, keyId: String? = nil) {
        self.value = value
        self.signature = signature
        self.keyId = keyId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = try container.decodeIfPresent(String.self, forKey: .value)
            ?? container.decodeIfPresent(String.self, forKey: .at)
        else {
            throw DecodingError.keyNotFound(
                CodingKeys.value,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Signed timestamp requires value or at"
                )
            )
        }
        self.value = value
        self.signature = try container.decodeIfPresent(String.self, forKey: .signature)
        self.keyId = try container.decodeIfPresent(String.self, forKey: .keyId)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
        try container.encodeIfPresent(signature, forKey: .signature)
        try container.encodeIfPresent(keyId, forKey: .keyId)
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case value, at, signature, keyId }
}

// MARK: - Channel emit receipt

/// One channel emit, as Harn records it. Returned by `channel_emit(...)`
/// in pipelines and persisted to the lifecycle audit stream.
public struct ChannelEmitReceipt: Codable, Equatable, Sendable {
    public var eventId: String
    public var nameResolved: String
    public var scope: String
    public var scopeId: String
    public var payloadHash: String
    public var payload: ACPValue
    public var emittedAt: ChannelSignedTimestamp
    public var emittedBy: String
    public var pipelineId: String?
    public var sessionId: String?
    public var tenantId: String?
    public var topic: String
    public var inserted: Bool
    public var spanId: UInt64?

    public init(
        eventId: String,
        nameResolved: String,
        scope: String,
        scopeId: String,
        payloadHash: String,
        payload: ACPValue,
        emittedAt: ChannelSignedTimestamp,
        emittedBy: String,
        pipelineId: String? = nil,
        sessionId: String? = nil,
        tenantId: String? = nil,
        topic: String,
        inserted: Bool,
        spanId: UInt64? = nil
    ) {
        self.eventId = eventId
        self.nameResolved = nameResolved
        self.scope = scope
        self.scopeId = scopeId
        self.payloadHash = payloadHash
        self.payload = payload
        self.emittedAt = emittedAt
        self.emittedBy = emittedBy
        self.pipelineId = pipelineId
        self.sessionId = sessionId
        self.tenantId = tenantId
        self.topic = topic
        self.inserted = inserted
        self.spanId = spanId
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, eventId, name, nameResolved, scope, scopeId, payloadHash, payload, emittedAt, emittedBy,
            pipelineId, sessionId, tenantId, topic, inserted, spanId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.eventId = try container.decodeStringLikeIfPresent(forKey: .id)
            ?? container.decodeStringLike(forKey: .eventId)
        self.nameResolved = try container.decodeIfPresent(String.self, forKey: .nameResolved)
            ?? container.decode(String.self, forKey: .name)
        self.scope = try container.decodeIfPresent(String.self, forKey: .scope) ?? "tenant"
        self.scopeId = try container.decodeIfPresent(String.self, forKey: .scopeId) ?? "default"
        self.payloadHash = try container.decodeIfPresent(String.self, forKey: .payloadHash) ?? ""
        self.payload = try container.decodeIfPresent(ACPValue.self, forKey: .payload) ?? .null
        self.emittedAt = try container.decode(ChannelSignedTimestamp.self, forKey: .emittedAt)
        self.emittedBy = try container.decodeIfPresent(String.self, forKey: .emittedBy) ?? "agent"
        self.pipelineId = try container.decodeIfPresent(String.self, forKey: .pipelineId)
        self.sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
        self.tenantId = try container.decodeIfPresent(String.self, forKey: .tenantId)
        self.topic = try container.decodeIfPresent(String.self, forKey: .topic)
            ?? "channels.\(scope).\(scopeId).\(nameResolved)"
        self.inserted = try container.decodeIfPresent(Bool.self, forKey: .inserted) ?? true
        self.spanId = try container.decodeIfPresent(UInt64.self, forKey: .spanId)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eventId, forKey: .eventId)
        try container.encode(nameResolved, forKey: .nameResolved)
        try container.encode(scope, forKey: .scope)
        try container.encode(scopeId, forKey: .scopeId)
        try container.encode(payloadHash, forKey: .payloadHash)
        try container.encode(payload, forKey: .payload)
        try container.encode(emittedAt, forKey: .emittedAt)
        try container.encode(emittedBy, forKey: .emittedBy)
        try container.encodeIfPresent(pipelineId, forKey: .pipelineId)
        try container.encodeIfPresent(sessionId, forKey: .sessionId)
        try container.encodeIfPresent(tenantId, forKey: .tenantId)
        try container.encode(topic, forKey: .topic)
        try container.encode(inserted, forKey: .inserted)
        try container.encodeIfPresent(spanId, forKey: .spanId)
    }
}

// MARK: - Channel match receipt

/// Summary of how a `ChannelMatchReceipt`'s registered handler resolved.
/// `kind` enumerates the cases Harn's `ChannelMatchResultSummary`
/// produces; readers should tolerate unknown kinds for forward-compat.
public struct ChannelMatchResultSummary: Codable, Equatable, Sendable {
    public var kind: String
    public var detail: String?

    public init(kind: String, detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }
}

/// CH-07 batched-dispatch summary stamped onto a `ChannelMatchReceipt`
/// when the binding accumulated events before dispatching.
public struct ChannelMatchBatchInfo: Codable, Equatable, Sendable {
    public var batchKey: String?
    public var size: Int
    public var windowMs: Int?
    public var constituentEventIds: [String]

    public init(
        batchKey: String? = nil,
        size: Int,
        windowMs: Int? = nil,
        constituentEventIds: [String] = []
    ) {
        self.batchKey = batchKey
        self.size = size
        self.windowMs = windowMs
        self.constituentEventIds = constituentEventIds
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case batchKey, size, count, windowMs, constituentEventIds }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.batchKey = try container.decodeIfPresent(String.self, forKey: .batchKey)
        self.size = try container.decodeIfPresent(Int.self, forKey: .size)
            ?? container.decodeIfPresent(Int.self, forKey: .count)
            ?? 0
        self.windowMs = try container.decodeIfPresent(Int.self, forKey: .windowMs)
        self.constituentEventIds = try container.decodeIfPresent(
            [String].self,
            forKey: .constituentEventIds
        ) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(batchKey, forKey: .batchKey)
        try container.encode(size, forKey: .size)
        try container.encodeIfPresent(windowMs, forKey: .windowMs)
        try container.encode(constituentEventIds, forKey: .constituentEventIds)
    }
}

/// One channel match — i.e. a registered subscriber fired in response
/// to a `ChannelEmitReceipt`. Persisted to the lifecycle audit stream
/// alongside emit receipts.
public struct ChannelMatchReceipt: Codable, Equatable, Sendable {
    public var eventId: String
    public var triggerId: String
    public var bindingKey: String
    public var nameResolved: String
    public var scope: String
    public var scopeId: String
    public var matchedAt: ChannelSignedTimestamp
    public var matchedInSessionId: String?
    public var batch: ChannelMatchBatchInfo?
    public var handlerKind: String
    public var handlerResult: ChannelMatchResultSummary
    public var spanId: UInt64?

    public init(
        eventId: String,
        triggerId: String,
        bindingKey: String,
        nameResolved: String,
        scope: String,
        scopeId: String,
        matchedAt: ChannelSignedTimestamp,
        matchedInSessionId: String? = nil,
        batch: ChannelMatchBatchInfo? = nil,
        handlerKind: String,
        handlerResult: ChannelMatchResultSummary,
        spanId: UInt64? = nil
    ) {
        self.eventId = eventId
        self.triggerId = triggerId
        self.bindingKey = bindingKey
        self.nameResolved = nameResolved
        self.scope = scope
        self.scopeId = scopeId
        self.matchedAt = matchedAt
        self.matchedInSessionId = matchedInSessionId
        self.batch = batch
        self.handlerKind = handlerKind
        self.handlerResult = handlerResult
        self.spanId = spanId
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, eventId, triggerId, bindingKey, nameResolved, scope, scopeId, matchedAt, matchedInSessionId,
            batch, handlerKind, handlerResult, spanId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.eventId = try container.decodeStringLikeIfPresent(forKey: .id)
            ?? container.decodeStringLike(forKey: .eventId)
        self.triggerId = try container.decode(String.self, forKey: .triggerId)
        self.bindingKey = try container.decode(String.self, forKey: .bindingKey)
        self.nameResolved = try container.decode(String.self, forKey: .nameResolved)
        self.scope = try container.decodeIfPresent(String.self, forKey: .scope) ?? "tenant"
        self.scopeId = try container.decodeIfPresent(String.self, forKey: .scopeId) ?? "default"
        self.matchedAt = try container.decode(ChannelSignedTimestamp.self, forKey: .matchedAt)
        self.matchedInSessionId = try container.decodeIfPresent(String.self, forKey: .matchedInSessionId)
        self.batch = try container.decodeIfPresent(ChannelMatchBatchInfo.self, forKey: .batch)
        self.handlerKind = try container.decodeIfPresent(String.self, forKey: .handlerKind) ?? "handler"
        self.handlerResult = try container.decode(
            ChannelMatchResultSummary.self,
            forKey: .handlerResult
        )
        self.spanId = try container.decodeIfPresent(UInt64.self, forKey: .spanId)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eventId, forKey: .eventId)
        try container.encode(triggerId, forKey: .triggerId)
        try container.encode(bindingKey, forKey: .bindingKey)
        try container.encode(nameResolved, forKey: .nameResolved)
        try container.encode(scope, forKey: .scope)
        try container.encode(scopeId, forKey: .scopeId)
        try container.encode(matchedAt, forKey: .matchedAt)
        try container.encodeIfPresent(matchedInSessionId, forKey: .matchedInSessionId)
        try container.encodeIfPresent(batch, forKey: .batch)
        try container.encode(handlerKind, forKey: .handlerKind)
        try container.encode(handlerResult, forKey: .handlerResult)
        try container.encodeIfPresent(spanId, forKey: .spanId)
    }
}

private extension KeyedDecodingContainer {
    func decodeStringLike(forKey key: Key) throws -> String {
        if let value = try decodeStringLikeIfPresent(forKey: key) {
            return value
        }
        throw DecodingError.keyNotFound(
            key,
            DecodingError.Context(
                codingPath: codingPath,
                debugDescription: "Expected string-like value for \(key.stringValue)"
            )
        )
    }

    func decodeStringLikeIfPresent(forKey key: Key) throws -> String? {
        if let string = try? decodeIfPresent(String.self, forKey: key),
           !string.isEmpty {
            return string
        }
        if let int = try? decodeIfPresent(Int64.self, forKey: key) {
            return String(int)
        }
        return nil
    }
}

// MARK: - session/update decoding

public extension ChannelEmitReceipt {
    /// Decode a `channel_emit_receipt` session/update envelope. Accepts
    /// the receipt at the merged envelope root, under `receipt`,
    /// `content`, or `_meta.harn.receipt` to absorb wire-shape drift
    /// while CH-06 finalizes the canonical routing.
    static func decode(fromSessionUpdate envelope: [String: ACPValue]) -> ChannelEmitReceipt? {
        decodeReceipt(fromSessionUpdate: envelope, keys: ["receipt", "channelEmit", "channel_emit", "emit"])
    }
}

public extension ChannelMatchReceipt {
    /// Decode a `channel_match_receipt` session/update envelope. Mirrors
    /// `ChannelEmitReceipt.decode(fromSessionUpdate:)`.
    static func decode(fromSessionUpdate envelope: [String: ACPValue]) -> ChannelMatchReceipt? {
        decodeReceipt(fromSessionUpdate: envelope, keys: ["receipt", "channelMatch", "channel_match", "match"])
    }
}

private func decodeReceipt<T: Decodable>(
    fromSessionUpdate envelope: [String: ACPValue],
    keys: [String]
) -> T? {
    let candidate = receiptCandidate(envelope: envelope, keys: keys)
    guard let jsonObject = candidate.jsonObject,
          JSONSerialization.isValidJSONObject(jsonObject),
          let data = try? JSONSerialization.data(withJSONObject: jsonObject)
    else {
        return nil
    }
    return try? JSONDecoder().decode(T.self, from: data)
}

private func receiptCandidate(
    envelope: [String: ACPValue],
    keys: [String]
) -> ACPValue {
    let rootMeta = envelope["_meta"]?.objectValue
    let harnMeta = rootMeta?["harn"]?.objectValue
    if let hit = firstValue(in: harnMeta, keys: keys) { return hit }
    if let hit = firstValue(in: rootMeta, keys: keys) { return hit }
    if let hit = firstValue(in: envelope, keys: keys) { return hit }
    if let content = envelope["content"]?.objectValue,
       let hit = firstValue(in: content, keys: keys) {
        return hit
    }
    if let bare = envelope["content"] { return bare }
    return .object(envelope)
}

private func firstValue(
    in object: [String: ACPValue]?,
    keys: [String]
) -> ACPValue? {
    guard let object else { return nil }
    for key in keys {
        if let value = object[key] {
            return value
        }
    }
    return nil
}
