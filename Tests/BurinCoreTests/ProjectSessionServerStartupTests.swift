import XCTest
@testable import BurinCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class ProjectSessionServerStartupTests: XCTestCase {
    func testTheServerGetsTheProjectsFoldersItsKeyAndThePrivacyLimit() {
        let tight = PrivacyProfile(inferenceReach: .localOnly)
        let env = ProjectSessionServerStartup.environment(
            projectRoot: "/tmp/workspace-a", apiKey: "external-serve-canary", privacyProfile: tight
        )
        XCTAssertEqual(env["HARN_PROJECT_ROOT"], "/tmp/workspace-a")
        XCTAssertEqual(env["HARN_STATE_DIR"], "/tmp/workspace-a/.harn")
        XCTAssertEqual(env["HARN_RUN_DIR"], "/tmp/workspace-a/.harn-runs")
        XCTAssertEqual(env["HARN_WORKTREE_DIR"], "/tmp/workspace-a/.harn/worktrees")
        XCTAssertEqual(env["HARN_SERVE_API_KEY"], "external-serve-canary")
        XCTAssertEqual(env[PrivacyProfile.hostBoundaryEnvironmentKey], tight.hostBoundaryJSON)
    }

    /// A run takes the project's choice as it is now. A server lives longer than that.
    func testPreparedAnswersTurnOffModelCallsForARunButNotForAServer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("prepared-answers-\(UUID())")
        let settings = root.appendingPathComponent(TestbenchRunSettings.file)
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = HarnVMBridge.modelCallsDisabledKey
        XCTAssertNil(HarnVMBridge.runtimeEnvironment(projectRoot: root.path)[key])

        try #"{"mode":"mock","mockFixturePath":""}"#.write(to: settings, atomically: true, encoding: .utf8)
        XCTAssertEqual(HarnVMBridge.runtimeEnvironment(projectRoot: root.path)[key], "1")
        XCTAssertNil(ProjectSessionServerStartup.environment(
            projectRoot: root.path, apiKey: "made-up", privacyProfile: PrivacyProfile()
        )[key])
    }

    func testIsPortAvailableTrueForUnboundPortFalseAfterBind() throws {
        // Round-trip: bind a kernel-allocated socket on 127.0.0.1, ask
        // the runtime whether the same port is available, expect false.
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #elseif canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        throw XCTSkip("no socket support")
        #endif
        let bound = socket(AF_INET, sockType, 0)
        XCTAssertGreaterThan(bound, -1)
        defer { close(bound) }
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0  // let the kernel pick
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var addrCopy = addr
        let bindResult = withUnsafePointer(to: &addrCopy) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                #if canImport(Darwin)
                return Darwin.bind(bound, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                return Glibc.bind(bound, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                return -1
                #endif
            }
        }
        XCTAssertEqual(bindResult, 0)

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                getsockname(bound, sock, &len)
            }
        }
        XCTAssertEqual(nameResult, 0)
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        XCTAssertGreaterThan(port, 0)

        XCTAssertFalse(
            ProjectSessionServerStartup.isPortAvailable(host: "127.0.0.1", port: port),
            "isPortAvailable should report `false` for a currently-bound port"
        )

        // A high port we are deliberately not binding should be available
        // assuming nothing else on the test machine grabbed it.
        XCTAssertTrue(ProjectSessionServerStartup.isPortAvailable(host: "127.0.0.1", port: 65_321))
    }
}
