import BurinCore
import XCTest
@testable import BurinApp

/// Two projects open in one app. Each gets the servers its own files name, and
/// only while its own folder is trusted. Every value here is made up.
@MainActor
final class ProjectToolServerTests: XCTestCase {
    private var base: URL!
    private var trust: WorkspaceTrustStore!
    private var secrets: RecordingSecrets!
    private var store: MCPConfigStore!
    private var service: MCPConnectionService!

    override func setUp() async throws {
        try await super.setUp()
        base = FileManager.default.temporaryDirectory.appendingPathComponent("tool-servers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        trust = WorkspaceTrustStore(filePath: base.appendingPathComponent("trust.json").path)
        secrets = RecordingSecrets()
        store = MCPConfigStore(configDirectory: base, clientSecretStore: secrets, trustStore: trust)
        service = MCPConnectionService(mcpStore: store)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
        try await super.tearDown()
    }

    private func project(_ name: String, server: String, trusted: Bool) throws -> String {
        let folder = base.appendingPathComponent(name)
        try writeServer(server, value: "value-\(name)", in: folder)
        if trusted { trust.setTrustLevel(.trusted, forProjectRoot: folder.path) }
        return folder.path
    }

    private func writeServer(_ server: String, value: String, in folder: URL) throws {
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent(".burin"), withIntermediateDirectories: true
        )
        let config = ["mcpServers": [server: ["command": "/nonexistent/server", "env": ["SAMPLE": value]]]]
        try JSONSerialization.data(withJSONObject: config)
            .write(to: folder.appendingPathComponent(".burin/mcp.json"))
    }

    /// What a turn in `root` is handed: name, value and working folder.
    private func handed(_ root: String) -> [String] {
        service.runtimeServerConfigs(projectRoot: root).map {
            "\($0.name) \($0.environment["SAMPLE"] ?? "-") \($0.workingDirectory == root ? "here" : "elsewhere")"
        }
    }

    func testAnUntrustedProjectGetsNoneOfATrustedProjectsServers() throws {
        let first = try project("first", server: "one", trusted: true)
        let second = try project("second", server: "two", trusted: false)
        for order in [[first, second], [second, first]] {
            order.forEach(store.showServers(of:))
            XCTAssertEqual(handed(first), ["one value-first here"])
            XCTAssertEqual(handed(second), [])
        }
    }

    func testServersOfTheSameNameKeepTheirOwnProjectsValues() throws {
        let first = try project("first", server: "tools", trusted: true)
        let second = try project("second", server: "tools", trusted: true)
        for order in [[first, second], [second, first]] {
            order.forEach(store.showServers(of:))
            XCTAssertEqual(handed(first), ["tools value-first here"])
            XCTAssertEqual(handed(second), ["tools value-second here"])
        }
    }

    func testTheNextTurnGetsNoneOnceTrustIsTakenAway() throws {
        let root = try project("first", server: "one", trusted: true)
        store.showServers(of: root)
        XCTAssertEqual(handed(root), ["one value-first here"])
        trust.setTrustLevel(.untrusted, forProjectRoot: root)
        XCTAssertEqual(handed(root), [])
        store.reloadShownServers(of: root)
        XCTAssertTrue(store.servers.isEmpty)
        trust.setTrustLevel(.trusted, forProjectRoot: root)
        XCTAssertEqual(handed(root), ["one value-first here"])
    }

    func testALinkedWorktreeOfATrustedRepositoryGetsItsOwnServers() throws {
        let repository = base.appendingPathComponent("repository")
        let worktree = base.appendingPathComponent("worktree")
        let entry = repository.appendingPathComponent(".git/worktrees/worktree")
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        try writeServer("tools", value: "value-worktree", in: worktree)
        try "gitdir: \(entry.path)\n".write(
            to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8
        )
        try "\(worktree.path)/.git\n".write(
            to: entry.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8
        )
        XCTAssertEqual(handed(worktree.path), [])
        trust.setTrustLevel(.trusted, forProjectRoot: repository.path)
        XCTAssertEqual(handed(worktree.path), ["tools value-worktree here"])
        trust.setTrustLevel(.untrusted, forProjectRoot: worktree.path)
        XCTAssertEqual(handed(worktree.path), [])
    }

    func testASignInSecretIsLookedUpOnlyInTheAskingProject() throws {
        let first = try project("first", server: "one", trusted: true)
        let second = try project("second", server: "two", trusted: true)
        secrets.values[first] = "value-first"
        var server = MCPServerConfig()
        server.clientSecretID = "mcp/sample"
        store.showServers(of: first)
        XCTAssertNil(try store.clientSecret(for: server, projectRoot: second))
        store.showServers(of: second)
        XCTAssertEqual(try store.clientSecret(for: server, projectRoot: first), "value-first")
        XCTAssertEqual(secrets.askedIn, [second, first])
    }

    /// Tool servers run inside a runtime process, and each window has its own.
    func testEachWindowHasItsOwnRuntime() {
        XCTAssertFalse(ConversationManager().workspaceRuntime === ConversationManager().workspaceRuntime)
    }

    /// A connection that finishes after Settings moved on belongs to the
    /// project it was started for.
    func testALateStatusChangesNeitherTheOtherProjectNorThePersonsFile() throws {
        let first = try project("first", server: "tools", trusted: true)
        let second = try project("second", server: "tools", trusted: true)
        store.showServers(of: first)
        var late = try XCTUnwrap(store.servers.first)
        late.statusMessage = "late"
        store.showServers(of: second)
        store.updateShownServer(late, projectRoot: first)
        XCTAssertEqual(store.servers.map(\.environmentVariables), [["SAMPLE": "value-second"]])
        XCTAssertEqual(store.servers.map(\.statusMessage), [""])
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent("mcp.json").path))

        let shownID = store.servers.first?.id
        late.environmentVariables = ["SAMPLE": "value-second"]
        store.updateShownServer(late, projectRoot: second)
        XCTAssertEqual(store.servers.map(\.statusMessage), ["late"])
        XCTAssertEqual(store.servers.first?.id, shownID, "the row stays the one being edited")
    }
}

private final class RecordingSecrets: MCPClientSecretStoring {
    var values: [String: String] = [:]
    var askedIn: [String] = []

    func clientSecret(secretID: String, projectRoot: String) throws -> String? {
        askedIn.append(projectRoot)
        return values[projectRoot]
    }

    func setClientSecret(_ value: String, secretID: String, projectRoot: String) throws {
        values[projectRoot] = value
    }
}
