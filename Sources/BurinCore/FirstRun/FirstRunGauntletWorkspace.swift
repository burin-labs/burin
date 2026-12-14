//
//  FirstRunGauntletWorkspace.swift
//  BurinCore
//
//  The disposable workspace an offline gauntlet run drives: a small project,
//  a Burin home of its own, a trust record for that project, and the replay
//  fixtures the turn stages consume.
//
//  It is hermetic on purpose. A gauntlet that wrote into the operator's real
//  `~/.burin` would both perturb the state it is trying to measure and leave
//  a trust grant behind for a throwaway directory.
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A provisioned scratch workspace plus the process-wide `BURIN_HOME` that
/// points at it.
public final class FirstRunGauntletWorkspace {
    /// The completion judge's answer for a run with no declared requirements.
    /// Harn's schema rejects unknown keys and only newer judges ask for a
    /// `goal_assessment`; they say so in their prompt, so the assessed answer is
    /// gated on that word and the plain answer is the fallback.
    static var completionJudgeRows: [[String: Any]] { [
        ["id": "completion-assessed", "scope": "completion.judge", "consume": "sticky",
         "match": "*goal_assessment*",
         "text": #"{"verdict":"done","detail":"The requested work was checked.","goal_assessment":{"kind":"unknown","evidence_refs":[]}}"#],
        ["id": "completion", "scope": "completion.judge", "consume": "sticky", "match": "*",
         "text": #"{"verdict":"done","detail":"The requested work was checked."}"#]
    ] }
    public let projectRoot: String
    public let burinHome: String
    /// Fixture that drives a turn to one real, verifiable tool call.
    public let toolCallFixturePath: String
    /// Path the fixture's tool call is expected to create. Checking this file
    /// is what proves `CoreToolExecutor` actually executed, rather than that
    /// the model merely emitted a tool call.
    public let expectedArtifactPath: String
    public let expectedArtifactContents = "first-run-gauntlet-ok\n"
    public var artifactVerifyCommand: String {
        let name = (expectedArtifactPath as NSString).lastPathComponent
        return "grep -Fxq first-run-gauntlet-ok \(name)"
    }
    /// File an ordinary build command writes. Only a spawned, sandboxed child
    /// can create it, so it proves the host can start a plain shell command
    /// (#11554: the confined macOS host refused every one).
    /// Both build files carry a name unique to this workspace, so a file left
    /// by an earlier run cannot pass for this run's build, and cleanup never
    /// deletes a `--project` file that happens to share a fixed name.
    public let buildArtifactPath: String
    private let buildMakefilePath: String
    public var buildCommand: String {
        let name = (buildArtifactPath as NSString).lastPathComponent
        let makefile = (buildMakefilePath as NSString).lastPathComponent
        return #"printf 'all:\n\techo built > \#(name)\n' > \#(makefile) && make -f \#(makefile)"#
    }
    public var buildVerifyCommand: String {
        "grep -Fxq built \((buildArtifactPath as NSString).lastPathComponent)"
    }
    /// Fixture for the IDE runtime: inspect, rewrite a symbol, build, verify, finish.
    public let ideRuntimeFixturePath: String
    public var nativeASTSourcePath: String {
        (projectRoot as NSString).appendingPathComponent(".gauntlet-fixtures/native-ast.rs")
    }
    private let nativeASTBefore = "fn gauntlet_value() -> u8 { 1 }\nfn gauntlet_neighbor() -> u8 { 3 }\n"
    private let nativeASTAfter = "fn gauntlet_value() -> u8 { 2 }\nfn gauntlet_neighbor() -> u8 { 3 }\n"

    public func resetNativeASTSource() throws {
        try nativeASTBefore.write(toFile: nativeASTSourcePath, atomically: true, encoding: .utf8)
    }

    public func nativeASTEditWasApplied() -> Bool {
        (try? String(contentsOfFile: nativeASTSourcePath, encoding: .utf8)) == nativeASTAfter
    }
    /// A fixture path that does not exist, used to induce a typed failure.
    public let missingFixturePath: String

    private let ownsProjectDirectory: Bool
    private let fileManager: FileManager
    /// What `BURIN_HOME` held before this workspace redirected it, so the
    /// process is left as it was found. An in-process caller that runs a
    /// gauntlet and then keeps working would otherwise carry a deleted scratch
    /// home for the rest of its life.
    private let previousBurinHome: String?

    /// Provision the workspace and install its `BURIN_HOME`.
    ///
    /// `setenv` is deliberate: `BurinPlatformPaths` reads the live process
    /// environment on every lookup, so this is the one call that redirects
    /// every downstream Burin path — trust ledger, agent state, session store —
    /// into the scratch home. It must run before anything touches
    /// `WorkspaceTrustStore.shared`.
    /// `carryPrivacyChoice` copies the person's saved inference destination into
    /// the scratch home. A live turn needs it: a home with no saved choice is
    /// local-only, so every hosted route would be refused before any call.
    public init(
        projectRoot: String?,
        carryPrivacyChoice: Bool = false,
        fileManager: FileManager = .default
    ) throws {
        self.fileManager = fileManager
        self.previousBurinHome = ProcessInfo.processInfo.environment["BURIN_HOME"]
        let savedPrivacy = carryPrivacyChoice ? try PrivacyProfile.loadSaved() : nil
        if let projectRoot {
            self.projectRoot = URL(fileURLWithPath: projectRoot).standardizedFileURL.path
            self.ownsProjectDirectory = false
        } else {
            let scratch = fileManager.temporaryDirectory
                .appendingPathComponent("burin-first-run-gauntlet-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
            self.projectRoot = scratch.resolvingSymlinksInPath().standardizedFileURL.path
            self.ownsProjectDirectory = true
        }

        let home = (self.projectRoot as NSString).appendingPathComponent(".burin-gauntlet-home")
        try fileManager.createDirectory(atPath: home, withIntermediateDirectories: true)
        self.burinHome = home
        setenv("BURIN_HOME", home, 1)
        if let savedPrivacy {
            try PrivacyProfile.update { $0 = savedPrivacy }
        }

        let fixtures = (self.projectRoot as NSString).appendingPathComponent(".gauntlet-fixtures")
        try fileManager.createDirectory(atPath: fixtures, withIntermediateDirectories: true)
        self.toolCallFixturePath = (fixtures as NSString).appendingPathComponent("tool-call.jsonl")
        self.ideRuntimeFixturePath = (fixtures as NSString).appendingPathComponent("ide-runtime-turn.jsonl")
        self.missingFixturePath = (fixtures as NSString)
            .appendingPathComponent("deliberately-absent.jsonl")
        self.expectedArtifactPath = (self.projectRoot as NSString)
            .appendingPathComponent("gauntlet-artifact.txt")
        let buildRun = UUID().uuidString.prefix(8).lowercased()
        self.buildArtifactPath = (self.projectRoot as NSString)
            .appendingPathComponent("gauntlet-build-\(buildRun).txt")
        self.buildMakefilePath = (self.projectRoot as NSString)
            .appendingPathComponent("gauntlet-\(buildRun).mk")

        try seedProject()
        try writeToolCallFixture()
        trustProject()
    }

    /// A project small enough to scan instantly but real enough that the agent
    /// pipeline's context assembly has something to read.
    ///
    /// Only ever seeded into a directory this workspace created. A `--project`
    /// run points at a checkout someone cares about, and a diagnostic that
    /// overwrites its `README.md` to measure it is not a diagnostic.
    private func seedProject() throws {
        guard ownsProjectDirectory else { return }
        let readme = """
        # First-run gauntlet scratch project

        Disposable workspace created by `burin-gauntlet`. Everything here is
        rewritten on each run.
        """
        try readme.write(
            toFile: (projectRoot as NSString).appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        let sample = """
        pub fn greet(name: string) -> string {
          return "hello ${name}"
        }
        """
        try sample.write(
            toFile: (projectRoot as NSString).appendingPathComponent("sample.harn"),
            atomically: true,
            encoding: .utf8
        )
    }

    /// A v1 scoped fixture: create the file, verify the written content, then
    /// finish. The `default` sticky entry answers auxiliary pipeline calls so
    /// they cannot consume the main turn's responses.
    private func writeToolCallFixture() throws {
        let artifactName = (expectedArtifactPath as NSString).lastPathComponent
        let contentLiteral = Self.jsonString(expectedArtifactContents)
        let completionJudge = try Self.completionJudgeRows.map { row in
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            guard let line = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            return line
        }
        let lines: [String] = [
            #"{"schemaVersion":1,"strictScopes":false}"#,
            #"{"id":"auxiliary","scope":"default","consume":"sticky","match":"*","text":"ok"}"#
            ] + completionJudge + [
            """
            {"id":"main-1","scope":"agent.main","consume":"once","match":"*",\
            "text":"Creating the gauntlet artifact.",\
            "tool_calls":[{"name":"edit","arguments":{"action":"create",\
            "path":"\(artifactName)","content":\(contentLiteral),"overwrite":true}}]}
            """,
            """
            {"id":"main-2","scope":"agent.main","consume":"once","match":"*",\
            "text":"Checking the written artifact.",\
            "tool_calls":[{"name":"run","arguments":{"command":\
            "\(artifactVerifyCommand)"}}]}
            """,
            """
            {"id":"main-3","scope":"agent.main","consume":"once","match":"*",\
            "text":"Created and checked the artifact.\\n\\n##DONE##"}
            """
        ]
        try lines.joined(separator: "\n").appending("\n").write(
            toFile: toolCallFixturePath,
            atomically: true,
            encoding: .utf8
        )
        let ideLines: [String] = [
            #"{"schemaVersion":1,"strictScopes":false}"#,
            #"{"id":"auxiliary","scope":"default","consume":"sticky","match":"*","text":"ok"}"#
            ] + completionJudge + [
            """
            {"id":"ide-outline","scope":"agent.main","consume":"once","match":"*",\
            "text":"Inspecting the requested symbol.",\
            "tool_calls":[{"name":"look","arguments":{\
            "file":".gauntlet-fixtures/native-ast.rs","intent":"outline"}}]}
            """,
            """
            {"id":"ide-ast-edit","scope":"agent.main","consume":"once","match":"*",\
            "text":"Updating the requested symbol.",\
            "tool_calls":[{"name":"edit","arguments":{"action":"replace_symbol",\
            "path":".gauntlet-fixtures/native-ast.rs","symbol_name":"gauntlet_value",\
            "new_text":"fn gauntlet_value() -> u8 { 2 }"}}]}
            """,
            """
            {"id":"ide-build","scope":"agent.main","consume":"once","match":"*",\
            "text":"Running the build.",\
            "tool_calls":[{"name":"run","arguments":{"command":\(Self.jsonString(buildCommand))}}]}
            """,
            """
            {"id":"ide-verify","scope":"agent.main","consume":"once","match":"*",\
            "text":"Checking the build output.",\
            "tool_calls":[{"name":"run","arguments":{"command":\(Self.jsonString(buildVerifyCommand))}}]}
            """,
            """
            {"id":"ide-done","scope":"agent.main","consume":"once","match":"*",\
            "text":"Built and checked.\\n\\n##DONE##"}
            """
        ]
        try ideLines.joined(separator: "\n").appending("\n").write(
            toFile: ideRuntimeFixturePath,
            atomically: true,
            encoding: .utf8
        )
    }

    /// Record the scratch project as trusted in the scratch home.
    ///
    /// Without this every mutating tool in the turn is refused by the
    /// untrusted-workspace rule, and the turn presents as "the model never
    /// called the tool" — the exact misreading bc#6599 documents.
    private func trustProject() {
        let store = WorkspaceTrustStore(
            filePath: (burinHome as NSString).appendingPathComponent("workspace-trust.json")
        )
        _ = store.setTrustLevel(.trusted, forProjectRoot: projectRoot)
    }

    public func isProjectTrusted() -> Bool {
        WorkspaceTrustStore(
            filePath: (burinHome as NSString).appendingPathComponent("workspace-trust.json")
        ).isTrusted(projectRoot: projectRoot)
    }

    /// Whether the process-wide trust store agrees that the scratch project is
    /// trusted.
    ///
    /// This is the ordering precondition made checkable. `WorkspaceTrustStore`
    /// resolves its file path once, in `init`, and `.shared` is a `static let`:
    /// whoever touches it first fixes it for the process. If anything reached
    /// `.shared` before this workspace called `setenv`, it is bound to the
    /// operator's real `~/.burin` and will not see the grant written here — so
    /// the turn stages would run against an untrusted workspace and report the
    /// silent-denial symptom of bc#6599 as a product failure.
    ///
    /// Returns the path `.shared` actually resolved, so a failure names the
    /// wrong file rather than asserting an unobserved cause.
    public func sharedTrustStoreBinding() -> (path: String, seesGrant: Bool) {
        let store = WorkspaceTrustStore.shared
        return (store.path, store.isTrusted(projectRoot: projectRoot))
    }

    public func artifactWasCreated() -> Bool {
        guard let actual = try? String(contentsOfFile: expectedArtifactPath, encoding: .utf8) else {
            return false
        }
        return actual.contains(expectedArtifactContents.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public func buildArtifactWasCreated() -> Bool {
        (try? String(contentsOfFile: buildArtifactPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "built"
    }

    public func resetArtifact() {
        try? fileManager.removeItem(atPath: expectedArtifactPath)
        try? fileManager.removeItem(atPath: buildArtifactPath)
        try? fileManager.removeItem(atPath: buildMakefilePath)
    }

    /// Remove what this run created.
    ///
    /// A scratch project goes away whole. A `--project` run must instead leave
    /// the workspace as it found it, so the things the gauntlet added — its
    /// home, its fixtures, and the turn's two artifacts — are removed
    /// individually. Nothing else in that directory is touched.
    public func cleanUp() {
        restoreBurinHome()
        if ownsProjectDirectory {
            try? fileManager.removeItem(atPath: projectRoot)
            return
        }
        try? fileManager.removeItem(atPath: burinHome)
        try? fileManager.removeItem(
            atPath: (projectRoot as NSString).appendingPathComponent(".gauntlet-fixtures")
        )
        try? fileManager.removeItem(atPath: expectedArtifactPath)
        try? fileManager.removeItem(atPath: buildArtifactPath)
        try? fileManager.removeItem(atPath: buildMakefilePath)
    }

    /// Put `BURIN_HOME` back the way this workspace found it.
    ///
    /// Note this cannot un-bind anything that already cached a path from the
    /// scratch home — `WorkspaceTrustStore.shared` in particular. It restores
    /// the environment for later lookups, which is all `setenv` ever changed.
    private func restoreBurinHome() {
        if let previousBurinHome {
            setenv("BURIN_HOME", previousBurinHome, 1)
        } else {
            unsetenv("BURIN_HOME")
        }
    }

    private static func jsonString(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let literal = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return literal
    }
}
