//
//  HarnWorkspaceGuidanceClientTests.swift
//  BurinCoreTests
//

import AcceptanceSupport
@testable import BurinCore
import XCTest

/// The IDE rules panel and the model's Project Rules block must name the same
/// files. They diverged because Swift restated the discovery rules and the
/// restatement did not know every tier.
///
/// FALSIFIER: restore a Swift-side discovery list and point the panel at it.
/// The editor-pack assertion below goes red, because a hand-maintained list is
/// exactly what omitted `.github/copilot-instructions.md`.
final class HarnWorkspaceGuidanceClientTests: XCTestCase {
    private var tempDir: String!

    override func setUp() {
        super.setUp()
        tempDir = NSTemporaryDirectory() + "workspace-guidance-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(
            atPath: tempDir,
            withIntermediateDirectories: true
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    private func write(_ relativePath: String, _ body: String) throws {
        let full = (tempDir as NSString).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            atPath: (full as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try body.write(toFile: full, atomically: true, encoding: .utf8)
    }

    /// The panel's file set is the prompt's file set, including a tier no
    /// Swift-side list ever carried.
    func testResolverReportsEveryTierThePromptLoads() async throws {
        // Spawns a real harn child, so it rides the same opt-in lane as the
        // other subprocess-backed tests.
        try SubprocessIntegrationTestSupport.requireOptIn()
        try write("AGENTS.md", "# root\nroot rule\n")
        try write("pkg/AGENTS.md", "# nested\nnested rule\n")
        // The load-bearing one. An editor pack is a tier the deleted
        // `ProjectRuleFileDiscovery` did not know, so a test built only from a
        // root `AGENTS.md` passes against the old code and proves nothing.
        try write(".github/copilot-instructions.md", "# copilot\ncopilot rule\n")
        try write(".burin/rules.md", "# burin\nburin rule\n")
        try write(".cursor/rules/swift.mdc", "# Swift\nUse typed boundaries.\n")

        let resolved = await HarnWorkspaceGuidanceClient.resolve(workspaceRoot: tempDir)
        let resolution = try XCTUnwrap(resolved)
        let paths = resolution.paths

        XCTAssertTrue(
            paths.contains(".github/copilot-instructions.md"),
            "an editor pack the prompt loads must reach the panel; got \(paths)"
        )
        XCTAssertTrue(paths.contains("AGENTS.md"), "got \(paths)")
        XCTAssertTrue(paths.contains("pkg/AGENTS.md"), "got \(paths)")
        XCTAssertTrue(paths.contains(".burin/rules.md"), "got \(paths)")
        XCTAssertTrue(paths.contains(".cursor/rules/swift.mdc"), "got \(paths)")
        try assertReadDependencies(resolution, workspaceRoot: tempDir, paths: ["AGENTS.md"])

        // Depth is carried through rather than recomputed, so a nested file is
        // distinguishable from a root one without re-parsing the path.
        let nested = try XCTUnwrap(resolution.sources.first { $0.path == "pkg/AGENTS.md" })
        XCTAssertEqual(nested.depth, 1)

        // Absolute paths are what the panel renders; they must rejoin to files
        // that exist, or the panel lists rows that open nothing.
        for absolute in resolution.absolutePaths(workspaceRoot: tempDir) {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: absolute),
                "panel path does not exist: \(absolute)"
            )
        }
    }

    func testGuidanceReusesTheNativePackageAndProjectsPersonalRuleSettings() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let childKey = "BURIN_GUIDANCE_SETTINGS_FIXTURE"
        if let root = ProcessInfo.processInfo.environment[childKey] {
            try await checkPersonalRuleSettings(
                missingManifest: ProcessInfo.processInfo.environment["BURIN_GUIDANCE_MISSING_MANIFEST"] == "1"
            )
            try String(ProcessInfo.processInfo.processIdentifier).write(
                toFile: root + "/completed-pid", atomically: true, encoding: .utf8
            )
            return
        }
        let root = URL(fileURLWithPath: tempDir).appendingPathComponent("child")
        for name in ["home", "tmp", "cache"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name), withIntermediateDirectories: true
            )
        }
        var environment = [
            "HOME": root.appendingPathComponent("home").path,
            "TMPDIR": root.appendingPathComponent("tmp").path,
            "HARN_CACHE_DIR": root.appendingPathComponent("cache").path,
            "BURIN_HOME": root.appendingPathComponent("home/.burin").path,
            "BURIN_SKIP_KEYCHAIN": "1",
            SubprocessIntegrationTestSupport.optInEnvKey: "1",
            childKey: root.path
        ]
        // A failed XCTest invocation prints its environment. Carry runner
        // paths only, never inherited provider or service credentials.
        for key in ["PATH", "SDKROOT", "DEVELOPER_DIR", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"] {
            environment[key] = ProcessInfo.processInfo.environment[key]
        }
        let selector = "BurinCoreTests.HarnWorkspaceGuidanceClientTests/testGuidanceReusesTheNativePackageAndProjectsPersonalRuleSettings"
        #if os(macOS)
        let original = Bundle(for: Self.self).bundleURL
        let copied = root.appendingPathComponent(original.lastPathComponent)
        try FileManager.default.copyItem(at: original, to: copied)
        let pipeline = try XCTUnwrap(HarnVMBridge.resolvePipeline(
            named: "internal/workspace-guidance", projectRoot: "", workspaceTrust: .untrusted
        ))
        XCTAssertTrue(pipeline.hasPrefix(original.path + "/"))
        let resourceRoot = URL(fileURLWithPath: pipeline)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manifest = copied.appendingPathComponent(
            String(resourceRoot.appendingPathComponent("harn-runtime.toml").path.dropFirst(original.path.count + 1))
        )
        let withheld = manifest.appendingPathExtension("withheld")
        let executable = "/usr/bin/xcrun"
        let arguments = ["xctest", "-XCTest", selector, copied.path]
        try FileManager.default.moveItem(at: manifest, to: withheld)
        environment["BURIN_GUIDANCE_MISSING_MANIFEST"] = "1"
        try runSettingsChild(executable: executable, arguments: arguments, root: root, environment: environment)
        try FileManager.default.moveItem(at: withheld, to: manifest)
        try FileManager.default.removeItem(at: root.appendingPathComponent("completed-pid"))
        environment["BURIN_GUIDANCE_MISSING_MANIFEST"] = nil
        environment["HARN_CACHE_DIR"] = root.appendingPathComponent("cache-present").path
        #else
        let executable = CommandLine.arguments[0]
        let arguments = [selector]
        #endif
        try runSettingsChild(executable: executable, arguments: arguments, root: root, environment: environment)
    }

    private func runSettingsChild(
        executable: String, arguments: [String], root: URL, environment: [String: String]
    ) throws {
        let result = try SubprocessDrain.run(
            executable: executable, arguments: arguments, currentDirectory: root.path,
            environment: environment, timeout: 90,
            drainQueueLabel: "burin.guidance-settings-test.drain"
        )
        XCTAssertEqual(result.exitCode, 0, result.combinedOutput)
        let childPID = try Int32(String(contentsOf: root.appendingPathComponent("completed-pid"), encoding: .utf8))
        XCTAssertNotNil(childPID, "the child must reach the actual settings assertions")
        XCTAssertNotEqual(childPID, ProcessInfo.processInfo.processIdentifier)
        FileHandle.standardError.write(Data(result.combinedOutput.utf8))
    }

    private func checkPersonalRuleSettings(missingManifest: Bool) async throws {
        #if os(macOS)
        let guidancePipeline = try XCTUnwrap(HarnVMBridge.resolvePipeline(
            named: "internal/workspace-guidance", projectRoot: "", workspaceTrust: .untrusted
        ))
        XCTAssertTrue(guidancePipeline.hasPrefix(Bundle(for: Self.self).bundlePath + "/"))
        var ancestor = Bundle(for: Self.self).bundleURL
        while ancestor.path != "/" {
            XCTAssertFalse(FileManager.default.fileExists(atPath: ancestor.appendingPathComponent("harn.toml").path))
            ancestor.deleteLastPathComponent()
        }
        #endif
        let home = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["HOME"]))
        let personal = home.appendingPathComponent(".claude/CLAUDE.md")
        try FileManager.default.createDirectory(
            at: personal.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try "# Personal\nUse plain language.\n".write(to: personal, atomically: true, encoding: .utf8)
        let workspace = URL(fileURLWithPath: tempDir).appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try "# Project\nKeep the project rule.\n".write(
            to: workspace.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8
        )
        let cursor = workspace.appendingPathComponent(".cursor/rules/swift.mdc")
        try FileManager.default.createDirectory(at: cursor.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "# Swift\nUse a single owner.\n".write(to: cursor, atomically: true, encoding: .utf8)

        let coldStart = Date()
        let withoutPersonal = await HarnWorkspaceGuidanceClient.resolve(
            workspaceRoot: workspace.path,
            agentSettings: AgentSettings(userRules: .init(includeOtherAgents: false))
        )
        let coldSeconds = Date().timeIntervalSince(coldStart)
        if missingManifest {
            XCTAssertNil(withoutPersonal, "withholding the package manifest must fail closed")
            XCTAssertEqual(try ownedPackages(), [])
            return
        }
        let first = try XCTUnwrap(withoutPersonal)
        XCTAssertTrue(first.paths.contains("AGENTS.md"))
        XCTAssertTrue(first.paths.contains(".cursor/rules/swift.mdc"))
        try assertReadDependencies(first, workspaceRoot: workspace.path, paths: ["AGENTS.md"])
        let personalPath = personal.resolvingSymlinksInPath().path
        XCTAssertFalse(first.paths.contains { resolvedPath($0, workspaceRoot: workspace.path) == personalPath })
        let firstPackages = try ownedPackages()
        XCTAssertEqual(firstPackages.count, 1, "guidance must use the native process-owned package")

        let warmStart = Date()
        let withPersonal = await HarnWorkspaceGuidanceClient.resolve(
            workspaceRoot: workspace.path,
            agentSettings: AgentSettings(userRules: .init(includeOtherAgents: true))
        )
        let warmSeconds = Date().timeIntervalSince(warmStart)
        let second = try XCTUnwrap(withPersonal)
        XCTAssertTrue(second.paths.contains("AGENTS.md"))
        XCTAssertTrue(second.paths.contains {
            resolvedPath($0, workspaceRoot: workspace.path) == personalPath
        }, "the live resolver must receive the enabled setting")
        try assertReadDependencies(second, workspaceRoot: workspace.path, paths: [personal.path])
        XCTAssertEqual(try ownedPackages(), firstPackages, "a second guidance request must reuse the package")
        let pipeline = try XCTUnwrap(HarnVMBridge.resolvePipeline(
            named: "mode/auto", projectRoot: "", workspaceTrust: .untrusted
        ))
        let nativeStage = try HarnBundledRuntimePackage.shared.stage(pipelineAt: pipeline)
        XCTAssertEqual(
            nativeStage.packageRoot?.resolvingSymlinksInPath(),
            firstPackages.first?.resolvingSymlinksInPath()
        )
        FileHandle.standardError.write(Data(
            "Workspace guidance phases: first_resolve=\(coldSeconds)s repeated_resolve=\(warmSeconds)s\n".utf8
        ))
    }

    private func ownedPackages() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil
        ).filter {
            HarnBundledRuntimePackage.owner(ofDirectoryNamed: $0.lastPathComponent)
                == .process(ProcessInfo.processInfo.processIdentifier)
        }.sorted { $0.path < $1.path }
    }

    private func assertReadDependencies(
        _ resolution: WorkspaceGuidanceResolution, workspaceRoot: String, paths: [String]
    ) throws {
        let readPaths = Set(try XCTUnwrap(resolution.dependencies).filter { $0.state == "read" }.map {
            resolvedPath($0.path, workspaceRoot: workspaceRoot)
        })
        for path in paths {
            XCTAssertTrue(readPaths.contains(resolvedPath(path, workspaceRoot: workspaceRoot)), "read dependencies: \(readPaths)")
        }
    }

    private func resolvedPath(_ path: String, workspaceRoot: String) -> String {
        URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: workspaceRoot, isDirectory: true))
            .resolvingSymlinksInPath().path
    }

    /// An empty workspace contributes no project rules; personal rules may still apply.
    func testEmptyWorkspaceResolvesWithoutInventingProjectRules() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let resolved = await HarnWorkspaceGuidanceClient.resolve(workspaceRoot: tempDir)
        let resolution = try XCTUnwrap(resolved)
        XCTAssertTrue(resolution.ok)
        XCTAssertTrue(resolution.paths.allSatisfy { ($0 as NSString).isAbsolutePath })
    }

    func testAbsolutePersonalSourcesAreNotJoinedToTheWorkspace() {
        let personal = (NSTemporaryDirectory() as NSString).appendingPathComponent("personal/AGENTS.md")
        let resolution = WorkspaceGuidanceResolution(ok: true, sources: [
            .init(path: personal, depth: 0),
            .init(path: "AGENTS.md", depth: 0)
        ])
        XCTAssertEqual(resolution.absolutePaths(workspaceRoot: tempDir), [
            personal,
            (tempDir as NSString).appendingPathComponent("AGENTS.md")
        ])
    }

    func testMissingDependencyMeasurementIsUnknownRatherThanEmpty() throws {
        let missing = try JSONDecoder().decode(
            WorkspaceGuidanceResolution.self,
            from: Data(#"{"ok":true,"sources":[]}"#.utf8)
        )
        XCTAssertNil(missing.watchPaths(workspaceRoot: tempDir))
        let measured = try JSONDecoder().decode(
            WorkspaceGuidanceResolution.self,
            from: Data(#"{"ok":true,"sources":[],"dependencies":[]}"#.utf8)
        )
        XCTAssertEqual(measured.watchPaths(workspaceRoot: tempDir), [])
    }

    func testEveryDependencyStateRemainsAWatchCandidate() throws {
        let resolution = try JSONDecoder().decode(
            WorkspaceGuidanceResolution.self,
            from: Data(#"{"ok":true,"sources":[],"dependencies":[{"path":"read.txt","state":"read"},{"path":"hop.txt","state":"hop_limit"},{"path":"cycle.txt","state":"cycle"},{"path":"/personal/missing.txt","state":"unreadable"}]}"#.utf8)
        )
        XCTAssertEqual(resolution.watchPaths(workspaceRoot: "/project"), [
            "/project/read.txt", "/project/hop.txt", "/project/cycle.txt", "/personal/missing.txt"
        ])
    }

    /// An unanswerable question is `nil`, not an empty resolution. Callers
    /// branch on this to avoid rendering "no guidance files" for a run that
    /// never got to look.
    func testAnUnresolvableBinaryReportsNilRatherThanAnEmptyAnswer() async {
        let resolution = await HarnWorkspaceGuidanceClient.resolve(
            workspaceRoot: tempDir,
            binaryResolver: { _ in nil }
        )
        XCTAssertNil(resolution)
    }

    func testStandaloneResolverReceivesTheSameTypedSettingsAsThePrompt() async {
        for includeOtherAgents in [false, true] {
            let settings = AgentSettings(userRules: .init(includeOtherAgents: includeOtherAgents))
            let resolution = await HarnWorkspaceGuidanceClient.resolve(
                workspaceRoot: tempDir,
                agentSettings: settings,
                binaryResolver: { config in
                    let json = config.extraEnvironment["BURIN_PIPELINE_INPUT_JSON"] ?? ""
                    let fields = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Bool]
                    XCTAssertEqual(fields, settings.pipelineInputFields)
                    return nil
                }
            )
            XCTAssertNil(resolution)
        }
    }

    /// An empty root is refused before any subprocess is staged.
    func testEmptyWorkspaceRootIsRefused() async {
        let resolution = await HarnWorkspaceGuidanceClient.resolve(workspaceRoot: "")
        XCTAssertNil(resolution)
    }

    func testResultLineIsReadFromTheLastPrefixedLine() {
        let stdout = """
        noise
        \(HarnWorkspaceGuidanceClient.resultPrefix){"ok":false,"sources":[]}
        \(HarnWorkspaceGuidanceClient.resultPrefix){"ok":true,"sources":[]}
        trailing
        """
        XCTAssertEqual(
            HarnWorkspaceGuidanceClient.extractResult(from: stdout),
            #"{"ok":true,"sources":[]}"#
        )
        XCTAssertNil(HarnWorkspaceGuidanceClient.extractResult(from: "no marker here"))
    }
}
