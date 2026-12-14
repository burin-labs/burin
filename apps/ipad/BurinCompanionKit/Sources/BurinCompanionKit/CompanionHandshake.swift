#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// The two plaintext frames that open every companion connection. Everything
/// after them is a `CompanionMessage` sealed by a `SecureChannel`.
///
/// 1. The device sends `ClientHello` with a fresh X25519 public key.
/// 2. The IDE answers `ServerHello` with its own fresh key.
/// 3. Both derive per-direction keys from the shared secret, both public keys,
///    and, when resuming, the device secret issued at pairing.
/// 4. The device's first sealed frame is `.hello`. Opening it proves both
///    sides hold the same keys; a party without the device secret cannot.
///
/// Pairing has no device secret yet, so both screens show `pairingCode`, a
/// short code derived from both public keys, and the person confirms they
/// match. A network attacker cannot make them match. The device secret is
/// then issued inside a sealed frame.
public enum HandshakeMessage: Codable, Sendable, Equatable {
    case clientHello(ClientHello)
    case serverHello(ServerHello)
    case rejected(Rejection)

    public struct ClientHello: Codable, Sendable, Equatable {
        public var protocolVersion: Int
        public var deviceID: String
        public var mode: HandshakeMode
        public var publicKey: Data

        public init(deviceID: String, mode: HandshakeMode, publicKey: Data) {
            self.protocolVersion = CompanionWire.protocolVersion
            self.deviceID = deviceID
            self.mode = mode
            self.publicKey = publicKey
        }
    }

    public struct ServerHello: Codable, Sendable, Equatable {
        public var publicKey: Data
        public var hostName: String

        public init(publicKey: Data, hostName: String) {
            self.publicKey = publicKey
            self.hostName = hostName
        }
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
    public static func decode(_ data: Data) throws -> HandshakeMessage {
        try JSONDecoder().decode(HandshakeMessage.self, from: data)
    }
}

/// Whether a device is pairing for the first time or resuming with the
/// secret it was issued.
public enum HandshakeMode: String, Codable, Sendable { case pair, resume }

/// One side's ephemeral key for a single connection.
public struct HandshakeKey: Sendable {
    let ephemeral: Curve25519.KeyAgreement.PrivateKey
    public var publicKey: Data { ephemeral.publicKey.rawRepresentation }

    public init() {
        ephemeral = Curve25519.KeyAgreement.PrivateKey()
    }
}

/// Seals and opens `CompanionMessage` frames for one connection. Each
/// direction has its own key and a counter used as the nonce, so a frame
/// cannot be replayed, reordered, or reflected back to its sender.
public final class SecureChannel: @unchecked Sendable {
    public enum Role: Equatable, Sendable { case device, host }
    public enum ChannelError: Error, Equatable { case badPeerKey, outOfOrder, unreadable }

    /// Six digits both screens show during pairing.
    public let pairingCode: String

    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let lock = NSLock()
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0

    /// - Parameters:
    ///   - devicePublicKey: the device's `ClientHello.publicKey`.
    ///   - hostPublicKey: the IDE's `ServerHello.publicKey`.
    ///   - deviceSecret: the secret issued at pairing; nil while pairing.
    public init(role: Role, ownKey: HandshakeKey, devicePublicKey: Data, hostPublicKey: Data, deviceSecret: Data?) throws {
        let peerData = role == .device ? hostPublicKey : devicePublicKey
        guard let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerData) else {
            throw ChannelError.badPeerKey
        }
        let shared = try ownKey.ephemeral.sharedSecretFromKeyAgreement(with: peer)
        let transcript = Data("burin-companion/\(CompanionWire.protocolVersion)".utf8) + devicePublicKey + hostPublicKey
        let salt = deviceSecret ?? Data()
        func key(_ direction: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: transcript + Data(direction.utf8), outputByteCount: 32)
        }
        let deviceToHost = key("device->host")
        let hostToDevice = key("host->device")
        sendKey = role == .device ? deviceToHost : hostToDevice
        receiveKey = role == .device ? hostToDevice : deviceToHost
        pairingCode = Self.pairingCode(devicePublicKey: devicePublicKey, hostPublicKey: hostPublicKey)
    }

    public func seal(_ message: CompanionMessage) throws -> Data {
        let plaintext = try message.encoded()
        let counter = lock.withLock { () -> UInt64 in
            defer { sendCounter += 1 }
            return sendCounter
        }
        return try ChaChaPoly.seal(plaintext, using: sendKey, nonce: try Self.nonce(counter)).combined
    }

    public func open(_ frame: Data) throws -> CompanionMessage {
        guard let box = try? ChaChaPoly.SealedBox(combined: frame) else { throw ChannelError.unreadable }
        return try lock.withLock {
            guard Data(box.nonce) == Data(try Self.nonce(receiveCounter)) else { throw ChannelError.outOfOrder }
            guard let plaintext = try? ChaChaPoly.open(box, using: receiveKey) else { throw ChannelError.unreadable }
            receiveCounter += 1
            return try CompanionMessage.decode(plaintext)
        }
    }

    /// Twelve bytes: four zero bytes then the big-endian counter.
    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(repeating: 0, count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    static func pairingCode(devicePublicKey: Data, hostPublicKey: Data) -> String {
        let digest = SHA256.hash(data: Data("burin-companion/pairing-code".utf8) + devicePublicKey + hostPublicKey)
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%06u", value % 1_000_000)
    }
}
#endif
