import Foundation
import XCTest
@testable import BurinCore
@testable import BurinApp

/// The private server that saved chats are read through, run for real.
final class ProjectSessionServerTests: XCTestCase {
    private var project: URL!

    override func setUpWithError() throws {
        project = FileManager.default.temporaryDirectory.appendingPathComponent("SessionServer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        project = HarnCanonicalSessionStore(projectRoot: project).projectRoot
    }

    override func tearDown() { try? FileManager.default.removeItem(at: project) }

    func testOneKeyedServerPerProjectThatStopsWhenIdleAndStartsAgain() async throws {
        let servers = ProjectSessionServer(idleLimit: 1.5)
        let launch = try launch()
        async let first = servers.client(for: launch)
        async let second = servers.client(for: launch)
        let clients = try await [first, second]
        XCTAssertEqual(clients[0].baseURL, clients[1].baseURL, "two windows share one server")
        XCTAssertEqual(clients[0].baseURL.host, "127.0.0.1")
        _ = try await clients[0].listSessions(limit: 1)

        let shells = await servers.processIDs
        let shell = try XCTUnwrap(shells[launch.projectRoot])
        let tree = try processes().filter { $0.pid == shell || $0.parent == shell }
        XCTAssertEqual(tree.count { $0.arguments.contains("serve api") && !$0.arguments.contains("burin-session-server") }, 1)
        let key = try XCTUnwrap(clients[0].apiKey)
        XCTAssertFalse(tree.contains { $0.arguments.contains(key) }, "the key must not be an argument")
        let stranger = LocalAgentServerClient(baseURL: clients[0].baseURL, apiKey: nil)
        do {
            _ = try await stranger.listSessions(limit: 1)
            XCTFail("a request without the key must be refused")
        } catch {}

        try await waitUntilGone(tree.map(\.pid), within: 6)
        let again = try await servers.client(for: launch)
        _ = try await again.listSessions(limit: 1)
        let restarted = try processes().filter { $0.arguments.contains(launch.pipelinePath) && $0.arguments.contains(port(again)) }
        XCTAssertFalse(restarted.isEmpty)
        await servers.stop(projectRoot: launch.projectRoot)
        try await waitUntilGone(restarted.map(\.pid), within: 3)
    }

    func testAServerThatDiesIsReplaced() async throws {
        let servers = ProjectSessionServer()
        let launch = try launch()
        let first = try await servers.client(for: launch)
        let server = try XCTUnwrap(processes().first { $0.arguments.contains(port(first)) && !$0.arguments.contains("burin-session-server") })
        kill(server.pid, SIGKILL)
        try await waitUntilGone([server.pid], within: 3)
        try await Task.sleep(for: .milliseconds(200))
        let second = try await servers.client(for: launch)
        _ = try await second.listSessions(limit: 1)
        await servers.stopAll()
    }

    private func port(_ client: LocalAgentServerClient) -> String { "127.0.0.1:\(client.baseURL.port ?? 0)" }

    private func launch() throws -> ProjectSessionServer.Launch {
        .init(
            projectRoot: project.path,
            pipelinePath: try XCTUnwrap(HarnVMBridge.resolvePipelineWithFallback(named: "mode/auto", projectRoot: project.path)),
            harnBinaryPath: try XCTUnwrap(HarnVMBridge.findHarnBinary(config: HarnVMConfig())),
            privacyProfile: PrivacyProfile()
        )
    }

    private struct Row { let pid: Int32; let parent: Int32; let arguments: String }

    private func processes() throws -> [Row] {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-Awwo", "pid=,ppid=,command="]
        let output = Pipe()
        ps.standardOutput = output
        try ps.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        return (String(bytes: data, encoding: .utf8) ?? "").split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), let parent = Int32(parts[1]) else { return nil }
            return Row(pid: pid, parent: parent, arguments: String(parts[2]))
        }
    }

    private func waitUntilGone(_ pids: [Int32], within seconds: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while try processes().contains(where: { pids.contains($0.pid) }) {
            guard Date() < deadline else { return XCTFail("still running after \(seconds) s") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
