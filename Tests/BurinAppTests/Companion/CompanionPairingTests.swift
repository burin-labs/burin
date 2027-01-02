import AcceptanceSupport
import BurinCompanionKit
import Network
import XCTest
@testable import BurinApp
@testable import BurinCore

/// The iPad's connection to the Mac over a real socket, with the real
/// handshake. Only the iPad's screen and the key store are stand-ins.
@MainActor
final class CompanionPairingTests: XCTestCase {
    func testAnIPadPairsStopsAChatSendsADrawingAndComesBackWithItsSecret() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("companion-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let flags = root.appendingPathComponent("flags.local.json")
        try Data(#"{"launch.ipadCompanion":true}"#.utf8).write(to: flags)
        setenv("BURIN_FLAGS_LOCAL_FILE", flags.path, 1)
        FeatureFlags.shared.refreshFromDisk()
        let bridge = CompanionBridge(store: CompanionDeviceStore(credentials: CredentialService(backend: MemoryKeys())))
        let deviceID = UUID().uuidString
        defer {
            bridge.forget(deviceID: deviceID)
            bridge.disable()
            unsetenv("BURIN_FLAGS_LOCAL_FILE")
            FeatureFlags.shared.refreshFromDisk()
            try? FileManager.default.removeItem(at: root)
        }
        let chat = ConversationManager(
            defaults: try XCTUnwrap(TestUserDefaults.suite("CompanionPairing-\(UUID())")), workspaceSideEffectsEnabled: false
        )
        chat.projectRoot = root.path
        bridge.bind(chat)
        bridge.beginPairing()
        await TestWait.until("the Mac listen", lastSeen: bridge.listenerState) { bridge.listenerState == "Listening" }
        let port = try XCTUnwrap(bridge.listener?.port)

        // Pair: both screens show one code, and the person confirms it on the Mac.
        let first = try TestIPad(port: port, deviceID: deviceID, secret: nil)
        await TestWait.until("the pairing request", lastSeen: first.seen) { !bridge.pairingRequests.isEmpty }
        let request = try XCTUnwrap(bridge.pairingRequests.first)
        XCTAssertEqual(request.code, first.channel?.pairingCode)
        XCTAssertNil(first.welcome, "nothing is sent before the person confirms")
        bridge.approvePairing(request)
        await TestWait.until("the issued secret", lastSeen: first.seen) { first.welcome?.issuedSecret != nil }
        let secret = try XCTUnwrap(first.welcome?.issuedSecret)
        try first.send(.pairingStored(PairingStored(stored: true)))
        await TestWait.until("the open project", lastSeen: first.seen) { first.transcript?.target == chat.companionTarget }
        XCTAssertEqual(bridge.pairedDevices.map(\.id), [deviceID])
        XCTAssertEqual(bridge.connectedDeviceIDs, [deviceID])

        // Send: the iPad follows a running chat and stops it.
        chat.isProcessing = true
        await TestWait.until("the running chat", lastSeen: first.seen) { first.transcript?.isRunning == true }
        let stop = CompanionControl(target: chat.companionTarget, action: .stop, executionID: first.transcript?.executionID)
        try first.send(.control(stop))
        await TestWait.until("the answer to Stop", lastSeen: first.seen) { first.stopped != nil }
        XCTAssertEqual(first.stopped, CompanionStopReceipt(controlID: stop.id, target: stop.target, status: .requested))
        XCTAssertFalse(chat.isProcessing)

        // Send a drawing into a project that has no chat store yet. The Mac checks
        // there whether it already has the drawing, so the store is made first. An
        // exploring drawing goes through all of that and then starts no turn.
        let store = HarnCanonicalSessionStore(projectRoot: root)
        XCTAssertFalse(store.exists)
        let page = SketchPage(index: 0, width: 4, height: 4, png: Data([1]), strokes: [], recognizedText: [])
        let drawing = Submission(
            id: UUID().uuidString, note: "a box", target: chat.companionTarget,
            attachments: [.sketch(Sketch(pages: [page])), .workIntent(WorkIntent(regionID: UUID(), revision: 1, mode: .explore))]
        )
        try first.send(.submit(drawing))
        await TestWait.until("the answer to the drawing", lastSeen: first.seen) { first.receipt != nil }
        await CompanionWorkspaces.stopServer(projectRoot: root.path)
        XCTAssertEqual(first.receipt?.submissionID, drawing.id)
        XCTAssertEqual(first.notice, "Exploring ink does not start work. Use Start task when the request is ready.")
        XCTAssertTrue(store.exists)

        // Come back: the secret alone is enough, and a wrong one is refused.
        first.close()
        await TestWait.until("the iPad gone") { bridge.connectedDeviceIDs.isEmpty }
        let stranger = try TestIPad(port: port, deviceID: deviceID, secret: Data(repeating: 7, count: 32))
        await TestWait.until("the refusal", lastSeen: stranger.seen) { stranger.refusal == .unknownDevice }
        XCTAssertNil(stranger.welcome)
        let second = try TestIPad(port: port, deviceID: deviceID, secret: secret)
        await TestWait.until("the chat after the return", lastSeen: second.seen) { second.transcript?.target == chat.companionTarget }
        XCTAssertNil(second.welcome?.issuedSecret)
        XCTAssertTrue(bridge.pairingRequests.isEmpty)
        second.close()
    }
}

private final class MemoryKeys: CredentialStoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func get(_ account: String) -> String? { lock.withLock { values[account] } }
    func set(_ account: String, value: String) { lock.withLock { values[account] = value } }
    func delete(_ account: String) { lock.withLock { values[account] = nil } }
    func listAccounts() -> [String] { lock.withLock { Array(values.keys) } }
}

/// The iPad's half of the connection, as `CompanionSession` drives it.
@MainActor
private final class TestIPad {
    private(set) var channel: SecureChannel?
    private(set) var welcome: Welcome?
    private(set) var transcript: TranscriptSnapshot?
    private(set) var stopped: CompanionStopReceipt?
    private(set) var receipt: SubmissionReceipt?
    private(set) var notice: String?
    private(set) var refusal: Rejection.Reason?
    private(set) var seen = "nothing"
    private let connection: CompanionConnection
    private let key = HandshakeKey()
    private let secret: Data?

    init(port: NWEndpoint.Port, deviceID: String, secret: Data?) throws {
        self.secret = secret
        // A WebSocket is refused when the address is only a host and a port.
        let address = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port.rawValue)/"))
        connection = CompanionConnection(endpoint: .url(address))
        let hello = try HandshakeMessage.clientHello(
            .init(deviceID: deviceID, mode: secret == nil ? .pair : .resume, publicKey: key.publicKey)
        ).encoded()
        let connection = connection
        connection.start { [weak self] event in
            // The main queue keeps the frames in order; each one counts.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch event {
                    case .ready: connection.send(frame: hello)
                    case .frame(let frame): self?.receive(frame)
                    case .closed(let reason): self?.seen += ", closed \(reason ?? "")"
                    case .unreachable: break
                    }
                }
            }
        }
    }

    func send(_ message: CompanionMessage) throws {
        connection.send(frame: try XCTUnwrap(channel).seal(message))
    }

    func close() { connection.close() }

    private func receive(_ frame: Data) {
        do {
            guard let channel else { return try receiveHandshake(frame) }
            // A refusal of the handshake comes in the clear.
            if case .rejected(let rejection)? = try? HandshakeMessage.decode(frame) {
                refusal = rejection.reason
                return
            }
            let message = try channel.open(frame)
            switch message {
            case .welcome(let value): welcome = value
            case .transcript(let value): transcript = value
            case .stopReceipt(let value): stopped = value
            case .submissionAccepted(let value): receipt = value
            case .notice(let value): notice = value.text
            default: break
            }
            seen = "a sealed message"
        } catch {
            seen = "an unreadable frame: \(error)"
        }
    }

    private func receiveHandshake(_ frame: Data) throws {
        switch try HandshakeMessage.decode(frame) {
        case .serverHello(let hello):
            channel = try SecureChannel(
                role: .device, ownKey: key, devicePublicKey: key.publicKey, hostPublicKey: hello.publicKey, deviceSecret: secret
            )
            try send(.hello(Hello(deviceName: "Test iPad")))
            seen = "the Mac's key"
        case .rejected(let rejection):
            refusal = rejection.reason
        case .clientHello:
            seen = "a device's greeting"
        }
    }
}
