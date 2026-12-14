//
//  DaemonTests.swift
//  BurinCoreTests
//
//  Tests for DaemonProtocol, DaemonPaths, DaemonClient, and AnyCodable.
//

import XCTest
@testable import BurinCore

final class DaemonTests: XCTestCase {

    private var tempDir: String!

    override static func setUp() {
        super.setUp()
        ProcessSignalSupport.ignoreSIGPIPE()
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "burin-daemon-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    // MARK: - DaemonPaths

    func testDaemonPathsConstruction() {
        let paths = DaemonPaths(projectRoot: "/tmp/myproject")
        XCTAssertEqual(paths.daemonDir, "/tmp/myproject/.burin/daemon")
        XCTAssertEqual(paths.stateFile, "/tmp/myproject/.burin/daemon/state.json")
        XCTAssertTrue(paths.socketPath.hasPrefix("/tmp/burin-daemon-"))
        XCTAssertTrue(paths.socketPath.hasSuffix(".sock"))
        XCTAssertEqual(paths.logFile, "/tmp/myproject/.burin/daemon/daemon.log")
        XCTAssertEqual(paths.lockFile, "/tmp/myproject/.burin/daemon/daemon.lock")
    }

    func testIsRunningReturnsFalseWithNoState() {
        let paths = DaemonPaths(projectRoot: tempDir)
        XCTAssertFalse(paths.isRunning())
    }

    func testReadStateReturnsNilWithNoFile() {
        let paths = DaemonPaths(projectRoot: tempDir)
        XCTAssertNil(paths.readState())
    }

    func testWriteAndReadState() throws {
        let paths = DaemonPaths(projectRoot: tempDir)
        let fm = FileManager.default
        try fm.createDirectory(atPath: paths.daemonDir, withIntermediateDirectories: true)

        let state = DaemonState(
            pid: 12345,
            socketPath: paths.socketPath,
            projectRoot: tempDir,
            startedAt: Date(),
            languages: ["swift", "typescript"]
        )
        let data = try JSONEncoder().encode(state)
        _ = fm.createFile(atPath: paths.stateFile, contents: data)

        let loaded = paths.readState()
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.pid, 12345)
        XCTAssertEqual(loaded?.languages, ["swift", "typescript"])
    }

    func testCleanupRemovesFiles() throws {
        let paths = DaemonPaths(projectRoot: tempDir)
        let fm = FileManager.default
        try fm.createDirectory(atPath: paths.daemonDir, withIntermediateDirectories: true)
        _ = fm.createFile(atPath: paths.stateFile, contents: Data("test".utf8))
        _ = fm.createFile(atPath: paths.socketPath, contents: nil)

        paths.cleanup()

        XCTAssertFalse(fm.fileExists(atPath: paths.stateFile))
        XCTAssertFalse(fm.fileExists(atPath: paths.socketPath))
    }

    // MARK: - DaemonRequest/Response codable

    func testRequestRoundTrip() throws {
        let request = DaemonRequest(id: "abc-123", method: "lsp/hover", params: [
            "path": .string("test.swift"),
            "line": .int(10),
            "character": .int(5)
        ])
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(DaemonRequest.self, from: data)

        XCTAssertEqual(decoded.id, "abc-123")
        XCTAssertEqual(decoded.method, "lsp/hover")
        XCTAssertEqual(decoded.params?["path"]?.stringValue, "test.swift")
        XCTAssertEqual(decoded.params?["line"]?.intValue, 10)
    }

    func testResponseWithResult() throws {
        let response = DaemonResponse(id: "abc", result: .string("pong"))
        let data = try JSONEncoder().encode(response)
        let decoded = try JSONDecoder().decode(DaemonResponse.self, from: data)

        XCTAssertEqual(decoded.id, "abc")
        XCTAssertEqual(decoded.result?.stringValue, "pong")
        XCTAssertNil(decoded.error)
    }

    func testResponseWithError() throws {
        let response = DaemonResponse(id: "abc", error: "something broke")
        let data = try JSONEncoder().encode(response)
        let decoded = try JSONDecoder().decode(DaemonResponse.self, from: data)

        XCTAssertEqual(decoded.id, "abc")
        XCTAssertNil(decoded.result)
        XCTAssertEqual(decoded.error, "something broke")
    }

    // MARK: - DaemonClient without running daemon

    func testClientIsAvailableReturnsFalse() {
        let client = DaemonClient(projectRoot: tempDir)
        XCTAssertFalse(client.isAvailable)
    }

    func testClientPingReturnsFalse() {
        let client = DaemonClient(projectRoot: tempDir)
        XCTAssertFalse(client.ping())
    }

    func testClientSendReturnsNil() {
        let client = DaemonClient(projectRoot: tempDir)
        XCTAssertNil(client.send(method: "ping"))
    }

    func testClientStateReturnsNil() {
        let client = DaemonClient(projectRoot: tempDir)
        XCTAssertNil(client.state)
    }

}

// MARK: - Workspace service cleanup and socket transport
extension DaemonTests {

    func testWorkspaceServiceControllerStopIfRunningFallsBackToKill() async {
        var cleanupCalled = false
        var killed: (Int32, Int32)?
        let controller = WorkspaceServiceController(
            projectRoot: tempDir,
            shutdownDaemon: { false },
            readState: {
                DaemonState(
                    pid: 5150,
                    socketPath: "/tmp/test.sock",
                    projectRoot: self.tempDir,
                    startedAt: Date(),
                    languages: []
                )
            },
            cleanupState: {
                cleanupCalled = true
            },
            killProcess: { pid, signal in
                killed = (pid, signal)
                return 0
            },
            sleepForNanoseconds: { _ in }
        )

        let outcome = await controller.stopIfRunning()

        XCTAssertEqual(outcome, .killed(5150))
        XCTAssertEqual(killed?.0, 5150)
        XCTAssertEqual(killed?.1, SIGTERM)
        XCTAssertTrue(cleanupCalled)
    }

    func testWorkspaceServiceControllerStopsOrphanedLockOwner() async throws {
        let paths = DaemonPaths(projectRoot: tempDir)
        try FileManager.default.createDirectory(
            atPath: paths.daemonDir,
            withIntermediateDirectories: true
        )
        try "777\n".write(toFile: paths.lockFile, atomically: true, encoding: .utf8)

        var cleanupCalled = false
        var killSignals: [(Int32, Int32)] = []
        let controller = WorkspaceServiceController(
            projectRoot: tempDir,
            ping: { false },
            shutdownDaemon: { false },
            readState: { nil },
            cleanupState: {
                cleanupCalled = true
            },
            killProcess: { pid, signal in
                killSignals.append((pid, signal))
                return 0
            },
            sleepForNanoseconds: { _ in }
        )

        let outcome = await controller.stopIfRunning()

        XCTAssertEqual(outcome, .killed(777))
        XCTAssertEqual(killSignals.map(\.0), [777, 777])
        XCTAssertEqual(killSignals.map(\.1), [0, SIGTERM])
        XCTAssertTrue(cleanupCalled)
    }

    func testDaemonSocketReadLineHandlesChunkBoundary() throws {
        // Spin up an AF_UNIX socket pair so readLine observes a real kernel
        // buffer rather than synthetic memory — this catches regressions
        // where the chunked loop miscomputes offsets at the 4 KiB boundary.
        var fds: [Int32] = [0, 0]
        let result = fds.withUnsafeMutableBufferPointer { buf in
            #if canImport(Glibc)
            return socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, buf.baseAddress)
            #else
            return socketpair(AF_UNIX, SOCK_STREAM, 0, buf.baseAddress)
            #endif
        }
        XCTAssertEqual(result, 0, "socketpair failed errno=\(errno)")
        defer {
            close(fds[0])
            close(fds[1])
        }

        // Payload that straddles two 4 KiB chunks with the newline well past
        // the first boundary: 6000 bytes of 'A', then newline, then 'ignored'.
        let payload = String(repeating: "A", count: 6000)
        let frame = payload + "\n" + "ignored-tail"
        let data = Data(frame.utf8)
        let wrote = data.withUnsafeBytes { ptr -> Int in
            write(fds[0], ptr.baseAddress, ptr.count)
        }
        XCTAssertEqual(wrote, data.count, "short write during test setup")

        let outcome = DaemonSocket.readLine(fd: fds[1])
        switch outcome {
        case .line(let body):
            XCTAssertEqual(body.count, 6000)
            XCTAssertEqual(body, Data(payload.utf8))
        default:
            XCTFail("expected .line outcome, got \(outcome)")
        }
    }

    func testDaemonSocketWriteLineAppendsNewline() throws {
        var fds: [Int32] = [0, 0]
        let result = fds.withUnsafeMutableBufferPointer { buf in
            #if canImport(Glibc)
            return socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, buf.baseAddress)
            #else
            return socketpair(AF_UNIX, SOCK_STREAM, 0, buf.baseAddress)
            #endif
        }
        XCTAssertEqual(result, 0, "socketpair failed errno=\(errno)")
        defer {
            close(fds[0])
            close(fds[1])
        }

        let outcome = DaemonSocket.writeLine(fd: fds[0], payload: Data("hello".utf8))
        switch outcome {
        case .success: break
        default: XCTFail("expected .success, got \(outcome)")
        }

        var readback = [UInt8](repeating: 0, count: 16)
        let bytesRead = readback.withUnsafeMutableBufferPointer { ptr in
            read(fds[1], ptr.baseAddress, ptr.count)
        }
        XCTAssertEqual(bytesRead, 6)
        XCTAssertEqual(Array(readback.prefix(6)), Array("hello\n".utf8))
    }

    func testDaemonSocketBindsOwnerOnly() throws {
        // The server socket must be created mode 0600 so other local users on a
        // shared host cannot connect to (and drive) the daemon's RPC surface.
        let dir = NSTemporaryDirectory()
        let path = (dir as NSString).appendingPathComponent("burin-daemon-test-\(getpid()).sock")
        unlink(path)
        defer { unlink(path) }

        guard let fd = DaemonSocket.openUnixServerSocket(path: path) else {
            XCTFail("openUnixServerSocket returned nil (errno=\(errno))")
            return
        }
        defer { close(fd) }

        var st = stat()
        XCTAssertEqual(stat(path, &st), 0, "stat failed errno=\(errno)")
        let permissionBits = st.st_mode & 0o777
        XCTAssertEqual(
            permissionBits, 0o600,
            "daemon socket must be owner-only; got \(String(permissionBits, radix: 8))"
        )
    }

}
