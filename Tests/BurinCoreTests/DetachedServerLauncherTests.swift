import XCTest
@testable import BurinCore

final class DetachedServerLauncherTests: XCTestCase {
    /// A cancelled or crashed test run never reaches its teardown; the server
    /// it started must still stop once that run's process is gone.
    func testServerStopsWhenItsOwnerExits() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("detached-server-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = Process()
        owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
        owner.arguments = ["600"]
        try owner.run()
        let server = try DetachedServerLauncher.launch(
            command: "/bin/sleep 600",
            pidFile: directory.appendingPathComponent("server.pid").path,
            logPath: directory.appendingPathComponent("server.log").path,
            owner: owner.processIdentifier
        )
        defer { kill(server, SIGKILL) }
        XCTAssertEqual(kill(server, 0), 0, "the server must outlive its launch shell")
        owner.terminate()
        owner.waitUntilExit()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, kill(server, 0) == 0 {
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertNotEqual(kill(server, 0), 0, "the server must stop once its owner exits")
    }

    func testShippingIDEServersHaveNoOwner() {
        XCTAssertNil(DetachedServerLauncher.ownerPID(environment: [:], isRunningTests: false))
        XCTAssertEqual(DetachedServerLauncher.ownerPID(environment: [:], isRunningTests: true), getpid())
        XCTAssertEqual(
            DetachedServerLauncher.ownerPID(environment: [DetachedServerLauncher.ownerEnvironmentKey: "42"],
                                            isRunningTests: true),
            42
        )
    }
}
