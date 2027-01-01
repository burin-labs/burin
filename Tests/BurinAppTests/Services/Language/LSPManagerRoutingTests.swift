import Foundation
import XCTest
@testable import BurinApp
@testable import BurinCore
@testable import LSPClient

@MainActor
final class LSPManagerRoutingTests: XCTestCase {
    private func installFixtureServer(in directory: URL) throws -> URL {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/lsp-scope-server.py")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let server = directory.appendingPathComponent("server.py")
        try FileManager.default.copyItem(at: fixture, to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        return server
    }

    private func fixtureEvidence(_ server: String) -> String {
        [".started", ".root", ".opened", ".stopped", ".stderr"].map { suffix in
            do {
                return "\(suffix): \(try String(contentsOfFile: server + suffix, encoding: .utf8).prefix(4096))"
            } catch {
                return "\(suffix): \(error.localizedDescription)"
            }
        }.joined(separator: "\n")
    }

    func testSiblingServersRouteDocumentsAndRecoverFromStartupFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-lsp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let alias = root.appendingPathComponent("alias")
        var configs: [LSPLanguageConfig] = []
        var serverPaths: [String] = []
        for name in ["first", "second"] {
            let package = root.appendingPathComponent(name)
            let server = try installFixtureServer(in: package)
            try name.write(to: package.appendingPathComponent("source.vendor"), atomically: true, encoding: .utf8)
            var config = LSPLanguageConfig(languageId: "vendor", serverName: name,
                candidates: [.init("/usr/bin/false"), .init(server.path)], arguments: [], fileExtensions: ["vendor"])
            config.scopeRoot = alias.appendingPathComponent(name).path
            configs.append(config)
            serverPaths.append(server.path)
        }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let manager = LSPManager(registry: LSPServerRegistry(configs: configs))
        manager.configure(projectRoot: alias.path)
        defer { manager.stopAll() }
        for name in ["first", "second", "first"] {
            let package = root.appendingPathComponent(name)
            let source = alias.appendingPathComponent("\(name)/source.vendor")
            _ = await manager.findReferences(path: source.path, line: 0, character: 0)
            let server = package.appendingPathComponent("server.py").path
            XCTAssertEqual(try? String(contentsOfFile: server + ".root", encoding: .utf8),
                LSPFileURI.uri(forPath: WorkspaceTrustStore.normalizedProjectRoot(package.path)), fixtureEvidence(server))
            XCTAssertEqual(try? String(contentsOfFile: server + ".opened", encoding: .utf8), name, fixtureEvidence(server))
            XCTAssertFalse(FileManager.default.fileExists(atPath: server + ".stopped"))
        }
        XCTAssertEqual(manager.activeServers, ["vendor": true], "UI status aggregates package sessions by language")
        manager.stopAll()
        for _ in 0..<100 where !serverPaths.allSatisfy({ FileManager.default.fileExists(atPath: $0 + ".stopped") }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(serverPaths.allSatisfy { FileManager.default.fileExists(atPath: $0 + ".stopped") })
    }

    func testFileStaysOpenInItsServerUntilTheLastPaneShowingItCloses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-lsp-panes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try installFixtureServer(in: root)
        var config = LSPLanguageConfig(languageId: "vendor", serverName: "panes",
            candidates: [.init(server.path)], arguments: [], fileExtensions: ["vendor"])
        config.scopeRoot = root.path
        let manager = LSPManager(registry: LSPServerRegistry(configs: [config]))
        manager.configure(projectRoot: root.path)
        defer { manager.stopAll() }
        let source = root.appendingPathComponent("source.vendor")
        try "text".write(to: source, atomically: true, encoding: .utf8)
        // A reply proves the server has read everything sent before it.
        func isClosed() async -> Bool {
            _ = await manager.findReferences(path: source.path, line: 0, character: 0)
            return FileManager.default.fileExists(atPath: server.path + ".closed")
        }

        await manager.openDocument(path: source.path, content: "text")
        await manager.openDocument(path: source.path, content: "text")
        await manager.closeDocument(path: source.path)
        let closedWithOnePaneLeft = await isClosed()
        XCTAssertFalse(closedWithOnePaneLeft, fixtureEvidence(server.path))

        await manager.closeDocument(path: source.path)
        let closedAtTheEnd = await isClosed()
        XCTAssertTrue(closedAtTheEnd, fixtureEvidence(server.path))
    }

    /// Keys are not sent one by one, but a request must never be answered for
    /// text that is no longer on screen.
    func testTypingIsSentAfterAPauseOrBeforeARequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-lsp-typing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try installFixtureServer(in: root)
        var config = LSPLanguageConfig(languageId: "vendor", serverName: "typing",
            candidates: [.init(server.path)], arguments: [], fileExtensions: ["vendor"])
        config.scopeRoot = root.path
        let manager = LSPManager(registry: LSPServerRegistry(configs: [config]))
        manager.configure(projectRoot: root.path)
        defer { manager.stopAll() }
        let source = root.appendingPathComponent("source.vendor").path
        try "on disk".write(toFile: source, atomically: true, encoding: .utf8)
        var settled = 0
        let observer = NotificationCenter.default.addObserver(forName: .editorTextSettled, object: nil, queue: nil) { note in
            if note.userInfo?["filePath"] as? String == source { MainActor.assumeIsolated { settled += 1 } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        func received() throws -> [[AnyHashable]] {
            guard let data = FileManager.default.contents(atPath: server.path + ".changed") else { return [] }
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[AnyHashable]])
        }

        await manager.openDocument(path: source, content: "unsaved")
        _ = await manager.findReferences(path: source, line: 0, character: 0)
        XCTAssertEqual(try String(contentsOfFile: server.path + ".opened", encoding: .utf8), "unsaved")
        XCTAssertEqual(try received(), [], "opening sends the text once")
        XCTAssertGreaterThan(settled, 0)

        // A request sends the latest text first, and only that.
        settled = 0
        for text in ["unsaved1", "unsaved12", "unsaved123"] { manager.updateDocument(path: source, content: text) }
        manager.updateDocument(path: source, content: "unsaved123")
        XCTAssertEqual(settled, 0)
        _ = await manager.documentSymbolsHierarchical(path: source)
        XCTAssertEqual(try received(), [[4, "unsaved123"]])
        XCTAssertEqual(settled, 1)

        // Otherwise a pause does.
        manager.updateDocument(path: source, content: "paused")
        for _ in 0..<200 where settled < 2 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(settled, 2)
        _ = await manager.findReferences(path: source, line: 0, character: 0)
        XCTAssertEqual(try received(), [[4, "unsaved123"], [5, "paused"]])

        // Closed and opened again before the server heard: versions still rise.
        manager.updateDocument(path: source, content: "last words")
        async let closing: Void = manager.closeDocument(path: source)
        async let opening: Void = manager.openDocument(path: source, content: "reopened")
        _ = await (closing, opening)
        _ = await manager.findReferences(path: source, line: 0, character: 0)
        let opened = try String(contentsOfFile: server.path + ".opened", encoding: .utf8)
        let changes = try received()
        XCTAssertTrue(opened == "reopened" || changes.last?.last == AnyHashable("reopened"), "\(opened) \(changes)")

        // A tab that is replaced can appear before the old one has gone.
        manager.updateDocument(path: source, content: "discarded")
        await manager.openDocument(path: source, content: "opened first")
        await manager.closeDocument(path: source)
        _ = await manager.findReferences(path: source, line: 0, character: 0)
        XCTAssertEqual(try received().last?.last, AnyHashable("opened first"))
    }

    /// If the two texts ever part, every later answer is about the wrong place.
    func testTheServerHasTheEditorsTextAfterAThousandEditsFromTwoPanes() async throws {
        for arguments in [["--edits"], []] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-lsp-edits-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let server = try installFixtureServer(in: root)
            var config = LSPLanguageConfig(languageId: "vendor", serverName: "edits",
                candidates: [.init(server.path)], arguments: arguments, fileExtensions: ["vendor"])
            config.scopeRoot = root.path
            let manager = LSPManager(registry: LSPServerRegistry(configs: [config]))
            manager.configure(projectRoot: root.path)
            defer { manager.stopAll() }
            let source = root.appendingPathComponent("source.vendor").path
            var text = "👍 let é = 1\r\nplain\n"
            try text.write(toFile: source, atomically: true, encoding: .utf8)
            func serversText() async throws -> [UInt8] {
                _ = await manager.findReferences(path: source, line: 0, character: 0)
                return Array(try XCTUnwrap(FileManager.default.contents(atPath: server.path + ".text")))
            }

            await manager.openDocument(path: source, content: text)
            await manager.openDocument(path: source, content: text)
            let pieces = ["x", "\n", "\r\n", "👍", "é", "e\u{301}", "👩‍👩‍👧", "a\nb", ""]
            for step in 0..<1_000 {
                var scalars = Array(text.unicodeScalars)
                let start = Int.random(in: 0...scalars.count)
                let end = min(scalars.count, start + Int.random(in: 0...3))
                scalars.replaceSubrange(start..<end, with: pieces.randomElement()!.unicodeScalars)
                text = String(String.UnicodeScalarView(scalars))
                // Both panes report each change.
                manager.updateDocument(path: source, content: text)
                manager.updateDocument(path: source, content: text)
                if step % 10 == 0 {
                    let received = try await serversText()
                    guard received == Array(text.utf8) else { return XCTFail("step \(step), \(arguments): \(fixtureEvidence(server.path))") }
                }
            }

            // A server that restarts gets the current text, sent or not.
            manager.updateDocument(path: source, content: text + "👍 unsent")
            manager.restartServer(forExtension: "vendor")
            try FileManager.default.removeItem(atPath: server.path + ".text")
            for _ in 0..<200 where manager.activeServers["vendor"] != true { try await Task.sleep(for: .milliseconds(25)) }
            let afterRestart = try await serversText()
            XCTAssertEqual(afterRestart, Array((text + "👍 unsent").utf8))

            // One pane closes with a change unsent; the other still needs it.
            manager.updateDocument(path: source, content: text + "last")
            await manager.closeDocument(path: source)
            let afterOnePane = try await serversText()
            XCTAssertEqual(afterOnePane, Array((text + "last").utf8))

            // Saving sends it without waiting for a pause.
            manager.updateDocument(path: source, content: text + "saved")
            await manager.sendWaitingText(of: source)
            func changes() throws -> String { try String(contentsOfFile: server.path + ".changed", encoding: .utf8) }
            for _ in 0..<200 where try !changes().contains("saved") { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertTrue(try changes().contains("saved"))

            // The last pane closes: nothing is sent for a file that is closed.
            manager.updateDocument(path: source, content: text + "never")
            await manager.closeDocument(path: source)
            try await Task.sleep(for: LSPManager.typingPause * 2)
            XCTAssertFalse(try String(contentsOfFile: server.path + ".changed", encoding: .utf8).contains("never"))
        }
    }

    /// The server is one a person installed, not one the project supplies.
    func testServersWaitForTrustAndStopWhenItIsTakenAway() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-lsp-trust-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try installFixtureServer(in: root)
        let installed = InstalledExtension(
            id: "vendor-language", identity: nil,
            contributions: [Contribution(kind: ContributionKind.language, id: "vendor", config: [
                "lsp": .string("./" + server.lastPathComponent), "extensions": .array([.string(".vendor")])
            ])],
            basePath: server.deletingLastPathComponent().path, isFirstParty: false, isEnabled: true
        )
        var trust = WorkspaceTrustLevel.untrusted
        let manager = LSPManager(projectRegistry: {
            LSPServerRegistry.forProject($0, workspaceTrust: trust, installedExtensions: [installed])
        })
        defer { manager.stopAll() }
        func left(_ suffix: String) -> Bool { FileManager.default.fileExists(atPath: server.path + suffix) }
        func waitFor(_ suffix: String) async throws {
            for _ in 0..<100 where !left(suffix) { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(left(suffix), suffix + "\n" + fixtureEvidence(server.path))
        }
        let source = root.appendingPathComponent("source.vendor")
        try "text".write(to: source, atomically: true, encoding: .utf8)

        manager.configure(projectRoot: root.path)
        await manager.openDocument(path: source.path, content: "text")
        _ = await manager.documentSymbolsHierarchical(path: source.path)
        manager.restartAll()
        XCTAssertFalse(left(".started"), fixtureEvidence(server.path))
        XCTAssertFalse(manager.activeServers.values.contains(true))

        trust = .trusted
        manager.configure(projectRoot: root.path)
        try await waitFor(".opened")

        trust = .untrusted
        manager.configure(projectRoot: root.path)
        try await waitFor(".stopped")
        XCTAssertFalse(manager.activeServers.values.contains(true))
    }

    func testAServerStillStartingWhenTrustIsTakenAwayNeverGetsAFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-lsp-revoked-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try installFixtureServer(in: root)
        let slow = root.appendingPathComponent("slow")
        try "#!/bin/sh\n: > \"$0.launched\"\nsleep 1\nexec '\(server.path)'\n".write(to: slow, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow.path)
        var config = LSPLanguageConfig(languageId: "vendor", serverName: "slow",
            candidates: [.init(slow.path)], arguments: [], fileExtensions: ["vendor"])
        config.scopeRoot = root.path
        let trusted = LSPServerRegistry(configs: [config])
        var trust = true
        let manager = LSPManager(projectRegistry: { _ in trust ? trusted : LSPServerRegistry(configs: []) })
        defer { manager.stopAll() }
        manager.configure(projectRoot: root.path)
        let source = root.appendingPathComponent("source.vendor").path
        try "text".write(toFile: source, atomically: true, encoding: .utf8)
        let opening = Task { await manager.openDocument(path: source, content: "text") }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: slow.path + ".launched") {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: slow.path + ".launched"))

        trust = false
        manager.configure(projectRoot: root.path)
        await opening.value
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.path + ".opened"), fixtureEvidence(server.path))
        XCTAssertFalse(manager.activeServers.values.contains(true))
    }

    /// A project's last tabs can be back before its servers are set up, and the
    /// server of the project left may still be starting then.
    func testTheNextProjectsOpenFileGetsItsServer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-lsp-next-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let (first, second) = (root.appendingPathComponent("first"), root.appendingPathComponent("second"))
        let server = try installFixtureServer(in: second)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        let slow = first.appendingPathComponent("slow")
        try "#!/bin/sh\n: > \"$0.launched\"\nsleep 1\nexit 1\n".write(to: slow, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow.path)
        let executables = [first.path: slow.path, second.path: server.path]
        let manager = LSPManager(projectRegistry: { project in
            LSPServerRegistry(configs: [LSPLanguageConfig(languageId: "vendor", serverName: "vendor",
                candidates: executables[project].map { [.init($0)] } ?? [], arguments: [], fileExtensions: ["vendor"])])
        })
        defer { manager.stopAll() }

        manager.configure(projectRoot: first.path)
        let left = Task { await manager.openDocument(path: first.appendingPathComponent("a.vendor").path, content: "left") }
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: slow.path + ".launched") {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: slow.path + ".launched"))
        await manager.closeDocument(path: first.appendingPathComponent("a.vendor").path)
        let restored = Task { await manager.openDocument(path: second.appendingPathComponent("b.vendor").path, content: "restored") }
        try await Task.sleep(for: .milliseconds(100))

        manager.configure(projectRoot: second.path)
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: server.path + ".opened") {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try? String(contentsOfFile: server.path + ".opened", encoding: .utf8), "restored", fixtureEvidence(server.path))
        _ = await (left.value, restored.value)
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(manager.activeServers, ["vendor": true])
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.path + ".stopped"), fixtureEvidence(server.path))
    }

    /// The outline asks once, soon after a file opens. A file restored at
    /// launch asks while its server is still starting.
    func testSymbolsAskedForWhileTheServerStartsWaitForIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-lsp-start-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try installFixtureServer(in: root)
        var config = LSPLanguageConfig(languageId: "vendor", serverName: "starting",
            candidates: [.init(server.path)], arguments: [], fileExtensions: ["vendor"])
        config.scopeRoot = root.path
        let manager = LSPManager(registry: LSPServerRegistry(configs: [config]))
        manager.configure(projectRoot: root.path)
        defer { manager.stopAll() }
        let source = root.appendingPathComponent("source.vendor").path
        try "text".write(toFile: source, atomically: true, encoding: .utf8)

        let opening = Task { await manager.openDocument(path: source, content: "text") }
        await Task.yield()
        let symbols = await manager.documentSymbolsHierarchical(path: source)
        await opening.value
        XCTAssertEqual(symbols.map(\.name), ["found"], fixtureEvidence(server.path))
    }

    func testStartupFailureEvidenceRetainsFixtureError() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-lsp-failure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try installFixtureServer(in: root)
        let source = root.appendingPathComponent("source.vendor")
        try "probe".write(to: source, atomically: true, encoding: .utf8)
        var config = LSPLanguageConfig(languageId: "vendor", serverName: "failing",
            candidates: [.init(server.path)], arguments: ["--fail-startup"],
            fileExtensions: ["vendor"])
        config.scopeRoot = root.path
        let manager = LSPManager(registry: LSPServerRegistry(configs: [config]))
        manager.configure(projectRoot: root.path)
        defer { manager.stopAll() }
        _ = await manager.findReferences(path: source.path, line: 0, character: 0)
        let evidence = fixtureEvidence(server.path)
        XCTAssertEqual(manager.activeServers["vendor"], false)
        XCTAssertEqual(try String(contentsOfFile: server.path + ".started", encoding: .utf8), "started")
        XCTAssertTrue(evidence.contains("controlled LSP startup failure"), evidence)
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.path + ".root"))
    }
}
