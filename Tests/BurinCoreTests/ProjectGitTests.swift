import AcceptanceSupport
import XCTest
@testable import BurinCore

/// A repository whose own configuration names helper programs. Each helper
/// leaves a file behind, so a run that reaches one is visible.
final class ProjectGitTests: XCTestCase {
    private var root = ""
    private var helpers = ""
    private var git = ""

    override func setUpWithError() throws {
        git = try XCTUnwrap(GitExecutableResolver.resolve())
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("project-git-\(UUID().uuidString)")
        root = base.appendingPathComponent("repo").path
        // Inside the repository, so a sandboxed pipeline could leave a file here too.
        helpers = base.appendingPathComponent("repo/helpers").path
        for directory in [root, helpers] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        try run(["init", "-q"])
        try write("helpers/\n", to: ".git/info/exclude")
        // Not this person's own signing setup.
        try run(["config", "commit.gpgsign", "false"])
        try run(["config", "gpg.format", "openpgp"])
        try write("*.txt filter=edits diff=words\n", to: ".gitattributes")
        try write("one\n", to: "note.txt")
        try run(["add", "."])
        try run(["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "one"])
        try addLessCommonPrograms()
        for key in ["core.fsmonitor", "diff.external", "diff.words.command", "diff.words.textconv", "filter.edits.clean"] {
            try run(["config", key, helper(named: key)])
        }
        try write("two\n", to: "note.txt")
        // Setting this up ran some of them.
        for name in helpersThatRan() { try FileManager.default.removeItem(atPath: helpers + "/ran-" + name) }
    }

    /// A filter with a name of its own in an included file, a nested repository,
    /// a signed commit, a hook, and a remote that is asked for a missing object.
    private func addLessCommonPrograms() throws {
        try write("*.txt filter=edits diff=words\n*.odd filter=a.name-9\n", to: ".gitattributes")
        try write("one\n", to: "file.odd")

        try run(["init", "-q", "nested"])
        try write("*.txt filter=inner\n", to: "nested/.gitattributes")
        try write("one\n", to: "nested/inner.txt")
        try run(["-C", "nested", "add", "."])
        try run(["-C", "nested", "-c", "commit.gpgsign=false", "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "one"])
        try run(["-c", "advice.addEmbeddedRepo=false", "add", "."])
        try run(["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "two"])
        try run(["-C", "nested", "config", "filter.inner.clean", helper(named: "nested")])
        try run(["-C", "nested", "config", "core.fsmonitor", helper(named: "nested")])
        try write("two\n", to: "nested/inner.txt")
        try write("two\n", to: "file.odd")
        try write("[filter \"a.name-9\"]\n\tclean = \(helper(named: "included"))\n", to: ".git/more")
        try run(["config", "include.path", "more"])

        let commit = try output(["cat-file", "commit", "HEAD"])
        let signature = "gpgsig -----BEGIN PGP SIGNATURE-----\n \n AAAA\n -----END PGP SIGNATURE-----\n\n"
        let end = try XCTUnwrap(commit.range(of: "\n\n"))
        try write(String(commit[..<end.lowerBound]) + "\n" + signature + commit[end.upperBound...], to: ".git/signed")
        let signed = try output(["hash-object", "-t", "commit", "-w", ".git/signed"]).trimmingCharacters(in: .newlines)
        try run(["update-ref", "HEAD", signed])
        try run(["config", "log.showSignature", "true"])
        try run(["config", "gpg.program", helper(named: "signature")])

        try FileManager.default.createDirectory(atPath: helpers + "/hooks", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: helper(named: "hook"), toPath: helpers + "/hooks/post-index-change")
        try run(["config", "core.hooksPath", helpers + "/hooks"])

        for (key, value) in [
            ("core.repositoryFormatVersion", "1"), ("extensions.partialClone", "origin"),
            ("remote.origin.url", "ssh://host.invalid/repo"), ("remote.origin.promisor", "true"),
            ("core.sshCommand", try helper(named: "connection"))
        ] { try run(["config", key, value]) }
    }

    /// People who use a content filter or a diff driver see what Git shows them.
    func testATrustedFolderIsLeftToGitExactly() throws {
        let environment = ["PATH": "/usr/bin", "GIT_CONFIG_COUNT": "0"]
        for arguments in [["status", "--porcelain"], ["diff", "HEAD"], ["log", "-p"], ["commit", "-m", "x"]] {
            let launch = ProjectGit.launch(
                arguments, at: root, executable: git, trusted: true, environment: environment
            )
            XCTAssertEqual(launch, ProjectGit(executable: git, arguments: arguments, environment: environment))
        }
        // Listings are contained in every folder, so they must not change either.
        for listing in [
            ["ls-files", "--cached", "--others", "--exclude-standard", "-z"], ["remote", "get-url", "origin"],
            ["rev-parse", "HEAD"], ["worktree", "list", "--porcelain"]
        ] {
            XCTAssertEqual(try launch(listing, trusted: false).stdout, try output(listing), "\(listing)")
        }
    }

    override func tearDown() {
        WorkspaceTrustStore.shared.forget(projectRoot: root)
        try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent)
    }

    func testReadsRunNoProjectProgramUntilTheFolderIsTrusted() throws {
        let reads = [
            ["status", "--porcelain"], ["diff", "HEAD"], ["diff", "--", "note.txt"], ["log", "-p", "-1"],
            ["blame", "--porcelain", "note.txt"], ["ls-files", "--cached", "--others"], ["show", "HEAD:note.txt"],
            ["log", "-1"], ["rev-parse", "HEAD"], ["worktree", "list", "--porcelain"], ["branch", "--format=%(refname:short)"]
        ]
        for read in reads {
            let result = try launch(read, trusted: false)
            XCTAssertEqual(result.exitCode, 0, "\(read): \(result.stderr)")
            XCTAssertFalse(result.stdout.isEmpty, "\(read) must still answer")
            XCTAssertEqual(helpersThatRan(), [], "\(read)")
        }
        XCTAssertEqual(
            try launch(["status", "--porcelain"], trusted: false).stdout, " M file.odd\n M note.txt\n"
        )
        let missing = ["show", String(repeating: "a", count: 40)]
        XCTAssertNotEqual(try launch(missing, trusted: false).exitCode, 0)
        XCTAssertEqual(helpersThatRan(), [])

        // The same reads reach the helpers once trusted, so the check above can fail.
        for read in reads + [missing] { _ = try launch(read, trusted: true) }
        XCTAssertEqual(helpersThatRan(), [
            "core.fsmonitor", "diff.external", "diff.words.command", "diff.words.textconv", "filter.edits.clean",
            "included", "nested", "signature", "hook", "connection"
        ])
    }

    func testChangesWaitForTrust() {
        for change in [
            ["add", "."], ["commit", "-m", "x"], ["checkout", "--", "note.txt"], ["pull"], ["push"],
            ["worktree", "add", "x"], ["branch", "-D", "x"], ["remote", "add", "x", "y"], ["-C", root, "merge", "x"]
        ] {
            XCTAssertNil(ProjectGit.launch(change, at: root, executable: git, trusted: false), "\(change)")
            XCTAssertNotNil(ProjectGit.launch(change, at: root, executable: git, trusted: true), "\(change)")
        }
    }

    func testOpeningAFolderLooksForItsRepositoryWithoutRunningItsPrograms() throws {
        let store = WorkspaceTrustStore(filePath: helpers + "/trust.json")
        store.recordDiscoveredWorktreeTrust(forProjectRoot: root)
        _ = try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: root)
        _ = WorkspaceSearchNativeBackend(projectRoot: root, fileManager: .default).candidateFiles(under: root)
        XCTAssertEqual(helpersThatRan(), [])
    }

    /// The atlas pipeline lists files and status with its own Git calls.
    func testABundledPipelineOnlyReadsUntilTheFolderIsTrusted() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        _ = try await ArchitectureAtlasService.shared.atlas(projectRoot: root, force: true)
        XCTAssertEqual(helpersThatRan(), [])
        let scan = await HarnHostlibScanner(projectRoot: root).scan()
        XCTAssertNil(scan)
        XCTAssertEqual(helpersThatRan(), [])

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
        _ = try await ArchitectureAtlasService.shared.atlas(projectRoot: root, force: true)
        XCTAssertTrue(helpersThatRan().contains("core.fsmonitor"), "\(helpersThatRan())")
    }

    func testAWorktreeFollowsItsRepositorysTrust() throws {
        let store = WorkspaceTrustStore(filePath: helpers + "/trust.json")
        let worktree = (root as NSString).deletingLastPathComponent + "/linked"
        try run(["-c", "core.hooksPath=/dev/null", "worktree", "add", "-q", worktree])
        XCTAssertFalse(store.allowsProjectPrograms(in: worktree))
        store.setTrustLevel(.trusted, forProjectRoot: root)
        XCTAssertTrue(store.allowsProjectPrograms(in: worktree))
        store.setTrustLevel(.untrusted, forProjectRoot: worktree)
        XCTAssertFalse(store.allowsProjectPrograms(in: worktree), "The folder's own answer wins.")
    }

    /// A folder's own `.git` file is not enough: the repository must name it too.
    func testAFolderCannotCallItselfAWorktree() throws {
        let base = (root as NSString).deletingLastPathComponent
        let store = WorkspaceTrustStore(filePath: helpers + "/trust.json")
        store.setTrustLevel(.trusted, forProjectRoot: root)
        try run(["-c", "core.hooksPath=/dev/null", "worktree", "add", "-q", base + "/linked"])
        func folder(_ name: String, pointingAt entry: String) throws -> String {
            let path = base + "/" + name
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try "gitdir: \(entry)\n".write(toFile: path + "/.git", atomically: true, encoding: .utf8)
            return path
        }
        func assertRefused(_ path: String, line: UInt = #line) {
            XCTAssertFalse(store.allowsProjectPrograms(in: path), line: line)
            XCTAssertNil(store.recordDiscoveredWorktreeTrust(forProjectRoot: path), line: line)
        }
        assertRefused(try folder("borrowed", pointingAt: root + "/.git/worktrees/linked"))
        assertRefused(try folder("missing", pointingAt: root + "/.git/worktrees/absent"))

        // An entry with an answer, but for some other folder.
        let entry = root + "/.git/worktrees/linked/gitdir"
        try (base + "/elsewhere/.git\n").write(toFile: entry, atomically: true, encoding: .utf8)
        assertRefused(base + "/linked")
        try "../../../../linked/.git\n".write(toFile: entry, atomically: true, encoding: .utf8)
        XCTAssertTrue(store.allowsProjectPrograms(in: base + "/linked"), "Git may write either path relative.")
        XCTAssertNotNil(store.recordDiscoveredWorktreeTrust(forProjectRoot: base + "/linked"))

        // A repository that says its files are in the trusted folder.
        try run(["init", "-q", base + "/other"])
        try run(["-C", base + "/other", "config", "core.worktree", root])
        assertRefused(base + "/other")
        let other = base + "/other/.git/worktrees/x"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        let pointed = try folder("pointed", pointingAt: other)
        try (pointed + "/.git\n").write(toFile: other + "/gitdir", atomically: true, encoding: .utf8)
        assertRefused(pointed)
    }

    func testAPipelineGetsNoGitWhenTheFoldersSettingsCannotBeListed() throws {
        let environment = ProcessInfo.processInfo.environment
        func status(_ limits: [String: String]) throws -> SubprocessDrainResult {
            try SubprocessDrain.run(
                executable: git, arguments: ["status", "--porcelain"], currentDirectory: root,
                environment: environment.merging(limits) { _, new in new }, timeout: 20
            )
        }
        let refused = ProjectGit.pipelineEnvironment(at: root, over: environment, executable: "/usr/bin/false")
        XCTAssertNotEqual(try status(refused).exitCode, 0)
        XCTAssertEqual(helpersThatRan(), [])
        let limits = ProjectGit.pipelineEnvironment(at: root, over: environment)
        XCTAssertEqual(limits, ProjectGit.pipelineEnvironment(at: root, over: environment), "A warm runtime compares these.")
        XCTAssertEqual(try status(limits).stdout, " M file.odd\n M note.txt\n")
        XCTAssertEqual(helpersThatRan(), [])
        XCTAssertEqual(try status([:]).exitCode, 0)
        XCTAssertFalse(helpersThatRan().isEmpty)
    }

    /// The Burin program this app starts replaces these limits with its own.
    /// `transport_environment_tests.rs` starts from the same file, so neither
    /// side can change its set alone.
    func testAPipelineReceivesTheLimitsTheBurinProgramExpects() throws {
        struct Shared: Decodable { let repository, submodules, inherited, limits: [String: String] }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("test-fixtures/untrusted-folder-git-limits.json")
        let shared = try JSONDecoder().decode(Shared.self, from: Data(contentsOf: file))
        let folder = root + "-shared"
        try run(["init", "-q", folder])
        for (key, value) in shared.repository { try run(["-C", folder, "config", key, value]) }
        for (key, value) in shared.submodules { try run(["-C", folder, "config", "--file", ".gitmodules", key, value]) }
        XCTAssertEqual(ProjectGit.pipelineEnvironment(at: folder, over: shared.inherited), shared.limits)

        // The session may see every one of them, the person's own included.
        let (environment, policy) = HarnPipelineLaunchEnvironment(
            environment: shared.inherited, sessionPolicy: .granting(environmentVariables: shared.inherited.keys)
        ).readingOnlyUntilTrusted(folder)
        XCTAssertEqual(environment, shared.inherited.merging(shared.limits) { _, new in new })
        XCTAssertEqual(Set(policy.grants.map(\.exposedEnvironmentVariable)), Set(environment.keys))
    }

    /// A turn that began before trust uses the folder's own Git setup from the
    /// first command after it, without a new session.
    @MainActor
    func testATurnUnderWayUsesTheFoldersGitOnceItIsTrusted() async throws {
        try await assertGitFollowsTrustDuringATurn(personal: [:], name: "")
    }

    @MainActor
    func testTheSettingsAPersonExportsStayBeforeAndAfterTrust() async throws {
        try await assertGitFollowsTrustDuringATurn(
            personal: ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "example.name", "GIT_CONFIG_VALUE_0": "Person"],
            name: "Person"
        )
    }

    /// Trust is given after the first command and taken away after the second.
    @MainActor
    private func assertGitFollowsTrustDuringATurn(personal: [String: String], name: String) async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let config = HarnVMConfig(
            timeoutSeconds: 60, extraEnvironment: ["HARN_SECRET_PROVIDERS": "env"].merging(personal) { _, new in new }
        )
        let launcher = try XCTUnwrap(HarnVMBridge.findRuntimeLauncher(config: config))
        let processModule = try SubprocessIntegrationTestSupport.harnStringLiteral(XCTUnwrap(HarnVMBridge.resolvePipeline(
            named: "lib/host/process", projectRoot: root, workspaceTrust: .trusted
        )))
        let fixture = URL(fileURLWithPath: helpers + "/fixture")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        try SubprocessIntegrationTestSupport.writeTrustedHostDispatchManifest(at: fixture)
        let pipeline = fixture.appendingPathComponent("status.harn")
        try """
        import { host_process_exec } from \(processModule)

        fn main(harness: Harness) {
          for _ in [1, 2, 3] {
            const status = host_process_exec(harness, {mode: "argv", argv: ["git", "status", "--porcelain"]})
            harness.stdio.println("EXIT " + to_string(status.exit_code) + " " + status.stderr)
            const name = host_process_exec(harness, {mode: "argv", argv: ["git", "config", "--default=", "example.name"]})
            harness.stdio.println("NAME<" + trim(name.stdout) + ">")
          }
        }
        """.write(to: pipeline, atomically: true, encoding: .utf8)

        let owner = HarnWorkspaceRuntime()
        let lease = try await owner.acquire(
            launcher: launcher, config: config, pipelinePath: pipeline.path, projectRoot: root, mode: nil
        )
        defer { owner.release(lease); owner.retire() }
        let ranBeforeEachAnswer = MutexBox(initialState: [Set<String>]())
        let output = MutexBox(initialState: "")
        lease.turn.bridge.onRequest = { [self] request in
            guard "\(request)".contains("workspace_trusted") else { return .null }
            // Two Git calls for each state: before trust, trusted, and not again.
            let asked = ranBeforeEachAnswer.withLock { asked in
                asked.append(helpersThatRan())
                if asked.count == 5 { removeMarks() }
                return asked.count
            }
            return .bool(asked == 3 || asked == 4)
        }
        lease.turn.bridge.onNotification = { _, params in
            if let text = params?["update"]?["content"]?["text"]?.stringValue { output.withLock { $0 += text } }
        }
        _ = try await lease.turn.run(.init(pipelinePath: pipeline.path, task: "status", projectRoot: root))
        let text = output.withLock { $0 }
        let ran = ranBeforeEachAnswer.withLock { $0 }
        XCTAssertEqual(ran.count, 6, text)
        XCTAssertEqual(ran.prefix(3), [[], [], []], "Nothing runs before trust. \(text)")
        XCTAssertTrue(ran.count > 3 && ran[3].contains("core.fsmonitor"), "\(ran) \(text)")
        XCTAssertEqual(helpersThatRan(), [], "Nothing runs once trust is taken away. \(text)")
        XCTAssertEqual(text.components(separatedBy: "EXIT 0").count, 4, text)
        XCTAssertEqual(text.components(separatedBy: "NAME<\(name)>").count, 4, text)
    }

    private func removeMarks() {
        for name in helpersThatRan() { try? FileManager.default.removeItem(atPath: helpers + "/ran-" + name) }
    }

    private func helper(named name: String) throws -> String {
        let path = helpers + "/run-\(name)"
        try "#!/bin/sh\n: > '\(helpers)/ran-\(name)'\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    private func helpersThatRan() -> Set<String> {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: helpers)) ?? []
        return Set(files.filter { $0.hasPrefix("ran-") }.map { String($0.dropFirst(4)) })
    }

    private func write(_ text: String, to name: String) throws {
        try text.write(toFile: root + "/" + name, atomically: true, encoding: .utf8)
    }

    private func launch(_ arguments: [String], trusted: Bool) throws -> SubprocessDrainResult {
        let launch = try XCTUnwrap(ProjectGit.launch(arguments, at: root, executable: git, trusted: trusted))
        return try SubprocessDrain.run(
            executable: git, arguments: launch.arguments, currentDirectory: root,
            environment: launch.environment, timeout: 20
        )
    }

    private func output(_ arguments: [String]) throws -> String {
        try SubprocessDrain.run(
            executable: git, arguments: arguments, currentDirectory: root, environment: nil, timeout: 20
        ).stdout
    }

    private func run(_ arguments: [String]) throws {
        let result = try SubprocessDrain.run(
            executable: git, arguments: arguments, currentDirectory: root, environment: nil, timeout: 20
        )
        XCTAssertEqual(result.exitCode, 0, result.stderr)
    }
}
