import Foundation
import Crypto

public enum FlowAtomBuildError: Error, Sendable {
    case invalidCharacterOffset
    case invalidAtomId(String)
}

public struct FlowTextOp: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case insert
        case delete
    }

    public let kind: Kind
    public let offset: UInt64
    public let content: String

    public init(kind: Kind, offset: UInt64, content: String) {
        self.kind = kind
        self.offset = offset
        self.content = content
    }

    public static func insert(
        in document: String,
        atCharacterOffset offset: Int,
        content: String
    ) throws -> FlowTextOp {
        FlowTextOp(
            kind: .insert,
            offset: try byteOffset(in: document, atCharacterOffset: offset),
            content: content
        )
    }

    public static func delete(in document: String, atCharacterOffset offset: Int, length: Int) throws -> FlowTextOp {
        guard length >= 0 else { throw FlowAtomBuildError.invalidCharacterOffset }
        let start = try stringIndex(in: document, atCharacterOffset: offset)
        let end = try stringIndex(in: document, atCharacterOffset: offset + length)
        return FlowTextOp(
            kind: .delete,
            offset: UInt64(document[..<start].utf8.count),
            content: String(document[start..<end])
        )
    }

    static func byteOffset(in document: String, atCharacterOffset offset: Int) throws -> UInt64 {
        let index = try stringIndex(in: document, atCharacterOffset: offset)
        return UInt64(document[..<index].utf8.count)
    }

    private static func stringIndex(in document: String, atCharacterOffset offset: Int) throws -> String.Index {
        guard offset >= 0, offset <= document.count else {
            throw FlowAtomBuildError.invalidCharacterOffset
        }
        return document.index(document.startIndex, offsetBy: offset)
    }
}

public struct FlowProvenance: Codable, Equatable, Sendable {
    public let principal: String
    public let persona: String
    public let agentRunId: String
    public let toolCallId: String?
    public let traceId: String
    public let transcriptRef: String
    public let timestamp: String

    enum CodingKeys: String, CodingKey {
        case principal
        case persona
        case agentRunId = "agent_run_id"
        case toolCallId = "tool_call_id"
        case traceId = "trace_id"
        case transcriptRef = "transcript_ref"
        case timestamp
    }

    public init(
        principal: String,
        persona: String,
        agentRunId: String,
        toolCallId: String? = nil,
        traceId: String,
        transcriptRef: String,
        timestamp: String = FlowProvenance.nowTimestamp()
    ) {
        self.principal = principal
        self.persona = persona
        self.agentRunId = agentRunId
        self.toolCallId = toolCallId
        self.traceId = traceId
        self.transcriptRef = transcriptRef
        self.timestamp = timestamp
    }

    public static func nowTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

public struct FlowAtomSignature: Codable, Equatable, Sendable {
    public let principalKey: String
    public let principalSig: String
    public let personaKey: String
    public let personaSig: String

    enum CodingKeys: String, CodingKey {
        case principalKey = "principal_key"
        case principalSig = "principal_sig"
        case personaKey = "persona_key"
        case personaSig = "persona_sig"
    }

    public init(principalKey: String, principalSig: String, personaKey: String, personaSig: String) {
        self.principalKey = principalKey
        self.principalSig = principalSig
        self.personaKey = personaKey
        self.personaSig = personaSig
    }
}

public struct FlowAtom: Codable, Equatable, Sendable {
    public let id: String
    public let ops: [FlowTextOp]
    public let parents: [String]
    public let provenance: FlowProvenance
    public let signature: FlowAtomSignature
    public let inverseOf: String?

    enum CodingKeys: String, CodingKey {
        case id
        case ops
        case parents
        case provenance
        case signature
        case inverseOf = "inverse_of"
    }

    public init(
        ops: [FlowTextOp],
        parents: [String] = [],
        provenance: FlowProvenance,
        inverseOf: String? = nil,
        signer: FlowAtomSigner = .shared
    ) throws {
        try parents.forEach(Self.validateAtomId)
        if let inverseOf {
            try Self.validateAtomId(inverseOf)
        }
        let body = try Self.canonicalBody(
            ops: ops,
            parents: parents,
            provenance: provenance,
            inverseOf: inverseOf
        )
        let digest = SHA256.hash(data: body)
        let idBytes = Data(digest)
        self.id = idBytes.map { String(format: "%02x", $0) }.joined()
        self.ops = ops
        self.parents = parents
        self.provenance = provenance
        self.inverseOf = inverseOf
        self.signature = try signer.sign(atomId: idBytes)
    }

    public static func fromYATAInsert(
        documentBefore: String,
        characterOffset: Int,
        text: String,
        context: FlowAtomBuildContext,
        signer: FlowAtomSigner = .shared
    ) throws -> FlowAtomEvent {
        let op = try FlowTextOp.insert(in: documentBefore, atCharacterOffset: characterOffset, content: text)
        let atom = try FlowAtom(ops: [op], parents: context.parents, provenance: context.provenance, signer: signer)
        return FlowAtomEvent(path: context.path, siteId: context.siteId, atom: atom)
    }

    public static func fromYATADelete(
        documentBefore: String,
        characterOffset: Int,
        length: Int,
        context: FlowAtomBuildContext,
        signer: FlowAtomSigner = .shared
    ) throws -> FlowAtomEvent {
        let op = try FlowTextOp.delete(in: documentBefore, atCharacterOffset: characterOffset, length: length)
        let atom = try FlowAtom(ops: [op], parents: context.parents, provenance: context.provenance, signer: signer)
        return FlowAtomEvent(path: context.path, siteId: context.siteId, atom: atom)
    }

    private static func validateAtomId(_ id: String) throws {
        guard id.count == 64, id.allSatisfy(\.isHexDigit) else {
            throw FlowAtomBuildError.invalidAtomId(id)
        }
    }

    static func canonicalBody(
        ops: [FlowTextOp],
        parents: [String],
        provenance: FlowProvenance,
        inverseOf: String?
    ) throws -> Data {
        var data = Data("FATM".utf8)
        data.append(1)
        data.appendUInt32LE(UInt32(ops.count))
        for op in ops {
            data.append(op.kind == .insert ? 0 : 1)
            data.appendUInt64LE(op.offset)
            data.appendLengthPrefixedString(op.content)
        }
        data.appendUInt32LE(UInt32(parents.count))
        for parent in parents {
            data.append(try Data(hexAtomId: parent))
        }
        data.appendLengthPrefixedString(provenance.principal)
        data.appendLengthPrefixedString(provenance.persona)
        data.appendLengthPrefixedString(provenance.agentRunId)
        if let toolCallId = provenance.toolCallId {
            data.append(1)
            data.appendLengthPrefixedString(toolCallId)
        } else {
            data.append(0)
        }
        data.appendLengthPrefixedString(provenance.traceId)
        data.appendLengthPrefixedString(provenance.transcriptRef)
        data.appendLengthPrefixedString(provenance.timestamp)
        if let inverseOf {
            data.append(1)
            data.append(try Data(hexAtomId: inverseOf))
        } else {
            data.append(0)
        }
        return data
    }
}

public struct FlowAtomBuildContext: Equatable, Sendable {
    public let path: String
    public let siteId: String
    public let provenance: FlowProvenance
    public let parents: [String]

    public init(path: String, siteId: String, provenance: FlowProvenance, parents: [String] = []) {
        self.path = path
        self.siteId = siteId
        self.provenance = provenance
        self.parents = parents
    }
}

public struct FlowAtomEvent: Codable, Equatable, Sendable {
    public let path: String
    public let siteId: String
    public let atom: FlowAtom

    enum CodingKeys: String, CodingKey {
        case path
        case siteId = "site_id"
        case atom
    }

    public init(path: String, siteId: String, atom: FlowAtom) {
        self.path = path
        self.siteId = siteId
        self.atom = atom
    }
}

public final class FlowAtomSigner: @unchecked Sendable {
    public static let shared = FlowAtomSigner()

    private let principalKey: Curve25519.Signing.PrivateKey
    private let personaKey: Curve25519.Signing.PrivateKey

    public init(
        principalKey: Curve25519.Signing.PrivateKey = Curve25519.Signing.PrivateKey(),
        personaKey: Curve25519.Signing.PrivateKey = Curve25519.Signing.PrivateKey()
    ) {
        self.principalKey = principalKey
        self.personaKey = personaKey
    }

    public func sign(atomId: Data) throws -> FlowAtomSignature {
        let principalSignature = try principalKey.signature(for: atomId)
        let personaSignature = try personaKey.signature(for: atomId)
        return FlowAtomSignature(
            principalKey: principalKey.publicKey.rawRepresentation.base64EncodedString(),
            principalSig: principalSignature.base64EncodedString(),
            personaKey: personaKey.publicKey.rawRepresentation.base64EncodedString(),
            personaSig: personaSignature.base64EncodedString()
        )
    }
}

private extension Data {
    init(hexAtomId raw: String) throws {
        guard raw.count == 64 else { throw FlowAtomBuildError.invalidAtomId(raw) }
        var bytes = Data()
        var index = raw.startIndex
        while index < raw.endIndex {
            let next = raw.index(index, offsetBy: 2)
            guard let byte = UInt8(raw[index..<next], radix: 16) else {
                throw FlowAtomBuildError.invalidAtomId(raw)
            }
            bytes.append(byte)
            index = next
        }
        self = bytes
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendUInt64LE(_ value: UInt64) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendLengthPrefixedString(_ value: String) {
        let bytes = Data(value.utf8)
        appendUInt32LE(UInt32(bytes.count))
        append(bytes)
    }
}
