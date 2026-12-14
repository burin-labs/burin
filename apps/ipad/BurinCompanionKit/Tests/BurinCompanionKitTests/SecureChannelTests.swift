#if canImport(CryptoKit)
import XCTest
@testable import BurinCompanionKit

/// Each test names the attack it rules out on the local-network link.
final class SecureChannelTests: XCTestCase {
    private let stop = CompanionMessage.control(CompanionControl(target: CompanionTarget(projectID: "/project", conversation: .session("session-a")), action: .stop))
    private func pair(deviceSecret: Data?, hostSecret: Data?) throws -> (device: SecureChannel, host: SecureChannel) {
        let deviceKey = HandshakeKey()
        let hostKey = HandshakeKey()
        let device = try SecureChannel(role: .device, ownKey: deviceKey, devicePublicKey: deviceKey.publicKey, hostPublicKey: hostKey.publicKey, deviceSecret: deviceSecret)
        let host = try SecureChannel(role: .host, ownKey: hostKey, devicePublicKey: deviceKey.publicKey, hostPublicKey: hostKey.publicKey, deviceSecret: hostSecret)
        return (device, host)
    }

    func testBothSidesTalkAndShowTheSamePairingCode() throws {
        let (device, host) = try pair(deviceSecret: nil, hostSecret: nil)
        XCTAssertEqual(device.pairingCode, host.pairingCode)
        XCTAssertEqual(device.pairingCode.count, 6)
        XCTAssertEqual(try host.open(device.seal(.hello(Hello(deviceName: "iPad")))), .hello(Hello(deviceName: "iPad")))
        XCTAssertEqual(try device.open(host.seal(stop)), stop)
    }

    /// Eavesdropping: a frame on the wire does not contain the plaintext.
    func testFramesDoNotCarryPlaintext() throws {
        let (device, _) = try pair(deviceSecret: nil, hostSecret: nil)
        let frame = try device.seal(.control(CompanionControl(target: CompanionTarget(projectID: "/project", conversation: .session("session-a")), action: .steer("SECRET-PLAN-42"))))
        XCTAssertNil(frame.range(of: Data("SECRET-PLAN-42".utf8)))
    }

    /// Impersonation on reconnect: without the device secret, nothing opens.
    func testWrongDeviceSecretCannotOpenFrames() throws {
        let (impostor, host) = try pair(deviceSecret: Data(repeating: 1, count: 32), hostSecret: Data(repeating: 2, count: 32))
        XCTAssertThrowsError(try host.open(impostor.seal(.hello(Hello(deviceName: "iPad"))))) {
            XCTAssertEqual($0 as? SecureChannel.ChannelError, .unreadable)
        }
    }

    func testMatchingDeviceSecretResumes() throws {
        let secret = Data(repeating: 7, count: 32)
        let (device, host) = try pair(deviceSecret: secret, hostSecret: secret)
        XCTAssertEqual(try host.open(device.seal(stop)), stop)
    }

    /// Replay: re-sending a captured "stop" is refused.
    func testReplayedFrameIsRefused() throws {
        let (device, host) = try pair(deviceSecret: nil, hostSecret: nil)
        let frame = try device.seal(stop)
        _ = try host.open(frame)
        XCTAssertThrowsError(try host.open(frame)) { XCTAssertEqual($0 as? SecureChannel.ChannelError, .outOfOrder) }
    }

    /// Reflection: a host frame bounced back to the host does not open.
    func testReflectedFrameIsRefused() throws {
        let (_, host) = try pair(deviceSecret: nil, hostSecret: nil)
        XCTAssertThrowsError(try host.open(host.seal(stop)))
    }

    /// Man in the middle during pairing: an attacker who swaps in its own key
    /// toward each side yields two different codes on the two screens.
    func testSubstitutedKeyChangesThePairingCode() throws {
        let deviceKey = HandshakeKey()
        let hostKey = HandshakeKey()
        let attacker = HandshakeKey()
        let deviceView = try SecureChannel(role: .device, ownKey: deviceKey, devicePublicKey: deviceKey.publicKey, hostPublicKey: attacker.publicKey, deviceSecret: nil)
        let hostView = try SecureChannel(role: .host, ownKey: hostKey, devicePublicKey: attacker.publicKey, hostPublicKey: hostKey.publicKey, deviceSecret: nil)
        XCTAssertNotEqual(deviceView.pairingCode, hostView.pairingCode)
    }

    func testHandshakeFramesRoundTrip() throws {
        let key = HandshakeKey()
        let frames: [HandshakeMessage] = [
            .clientHello(.init(deviceID: "d", mode: .resume, publicKey: key.publicKey)),
            .serverHello(.init(publicKey: key.publicKey, hostName: "mac")),
            .rejected(Rejection(reason: .unknownDevice, detail: "pair again"))
        ]
        for frame in frames {
            XCTAssertEqual(try HandshakeMessage.decode(frame.encoded()), frame)
        }
    }
}
#endif
