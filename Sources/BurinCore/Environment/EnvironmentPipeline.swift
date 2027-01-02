//
//  EnvironmentPipeline.swift
//  BurinCore
//
//  One-shot bridge to the shared Harn environment implementation
//  (`workspace/env-readonly.harn`, backed by `lib/host/env-profile.harn` and
//  `lib/host/env-diagnose.harn`). The profile derivation and diagnosis logic
//  used to exist natively in Swift (RepoEnvironmentProfileBuilder,
//  ProjectEnvironmentDiagnosisMaterializer) AND in Rust for the TUI; both
//  hosts now run the single Harn implementation through the pinned harn
//  binary. The module needs no Burin host bridge — it derives everything from
//  on-disk project markers via harn-hostlib — so a bare `harn run` suffices.
//

import Foundation

public enum EnvironmentPipeline {
    /// Derive the deterministic repo environment profile through the shared
    /// Harn implementation. Returns nil when the pinned harn binary or the
    /// bundled pipeline cannot be found or the run fails; callers treat that
    /// as "no profile" rather than falling back to a second implementation.
    public static func deriveProfile(projectRoot: String) -> RepoEnvironmentProfile? {
        guard let data = try? runEnvPipeline(
            projectRoot: projectRoot,
            action: "profile",
            extraArgs: [],
            extraInput: [:]
        ) else {
            return nil
        }
        return try? JSONDecoder().decode(RepoEnvironmentProfile.self, from: data)
    }

    /// Detect developer tools through the shared Harn detector.
    ///
    /// `toolIds` empty means the whole catalog. Returns nil when the pipeline
    /// cannot be run at all, which callers must keep distinct from an empty
    /// result: a machine with no tools installed is a legitimate answer, and
    /// bc#8991 is what happens when the two are folded together.
    public static func scanTools(
        projectRoot: String,
        toolIds: [String] = []
    ) -> [DetectedTool]? {
        // Some tools pick their version from files in the folder they start in.
        let trusted = WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot)
        guard let data = try? runEnvPipeline(
            projectRoot: trusted ? projectRoot : NSTemporaryDirectory(),
            action: "scan",
            extraArgs: [],
            extraInput: ["tool_ids": toolIds]
        ) else {
            return nil
        }
        guard let envelope = try? JSONDecoder().decode(ScanEnvelope.self, from: data),
              envelope.ok else {
            return nil
        }
        return envelope.tools.map { $0.detectedTool() }
    }

    /// Inspect the repo environment profile (disk mode) through the shared
    /// Harn `doctor` action: validate `.burin/environment-profile.json` when
    /// present, else the derived profile. Throws when the pipeline cannot
    /// be run; callers fall back to a minimal report rather than a second
    /// native validator (the validation contract lives only in Harn now).
    public static func doctorInspection(
        projectRoot: String
    ) throws -> RepoEnvironmentProfileDoctorInspection {
        let data = try runEnvPipeline(projectRoot: projectRoot, action: "doctor", extraArgs: [], extraInput: [:])
        guard let inspection = decodeDoctorInspection(
            data,
            fallbackProfile: EnvironmentPipeline.deriveProfile(projectRoot: projectRoot)
                ?? RepoEnvironmentProfile()
        ) else { throw EnvironmentPipelineFailure.noAnswer }
        return inspection
    }

    /// Decode the typed host projection of the shared Harn doctor envelope.
    /// Kept separate from process launch so hosts can prove boundary behavior
    /// with deterministic contract fixtures instead of recursively booting a
    /// second Harn runtime from every unit test.
    static func decodeDoctorInspection(
        _ data: Data,
        fallbackProfile: @autoclosure () -> RepoEnvironmentProfile
    ) -> RepoEnvironmentProfileDoctorInspection? {
        // Decode the report INDEPENDENTLY of the profile: a saved profile that is
        // valid JSON but structurally incomplete (missing required fields)
        // produces a correct `valid: false` report yet cannot decode into the
        // typed `RepoEnvironmentProfile`. Decoding the whole envelope at once
        // would discard that report and silently mask a broken profile.
        guard let envelope = try? JSONDecoder().decode(DoctorEnvelope.self, from: data) else {
            return nil
        }
        if let profile = try? JSONDecoder().decode(DoctorProfileEnvelope.self, from: data).profile {
            return RepoEnvironmentProfileDoctorInspection(
                profile: profile,
                report: envelope.report,
                usingDetectedFallback: envelope.usingDetectedFallback
            )
        }
        // The saved profile is present but not decodable into the typed model
        // (unparseable or structurally incomplete). Mirror the retired native
        // `inspect`: substitute the derived profile and flag the fallback so the
        // worktree-manager save gate still fires.
        return RepoEnvironmentProfileDoctorInspection(
            profile: fallbackProfile(),
            report: envelope.report,
            usingDetectedFallback: true
        )
    }

    /// Validate a specific (possibly not-yet-saved) profile through the shared
    /// Harn `doctor` action (inline mode) and return its report. Backs the
    /// IDE's "validate before save" path.
    public static func doctorReport(
        profile: RepoEnvironmentProfile,
        projectRoot: String,
        source: String,
        profileExists: Bool
    ) throws -> RepoEnvironmentProfileDoctorReport {
        let profileObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile))
        let input: [String: Any] = [
            "profile": profileObject,
            "source": source,
            "profile_exists": profileExists
        ]
        let data = try runEnvPipeline(projectRoot: projectRoot, action: "doctor", extraArgs: [], extraInput: input)
        guard let report = decodeDoctorReport(data) else { throw EnvironmentPipelineFailure.noAnswer }
        return report
    }

    /// Decode just the report projection used by the validate-before-save
    /// path. The Harn pipeline owns validation policy; this seam owns only the
    /// Swift transport contract.
    static func decodeDoctorReport(_ data: Data) -> RepoEnvironmentProfileDoctorReport? {
        (try? JSONDecoder().decode(DoctorEnvelope.self, from: data))?.report
    }

    /// Decodes the report + fallback flag from the `{report, profile,
    /// usingDetectedFallback}` envelope emitted by the Harn `doctor` action.
    /// `profile` is decoded separately (`DoctorProfileEnvelope`) so an
    /// undecodable profile cannot discard a valid report.
    private struct DoctorEnvelope: Decodable {
        var report: RepoEnvironmentProfileDoctorReport
        var usingDetectedFallback: Bool
    }

    /// Decodes just the typed `profile` from the doctor envelope; fails when the
    /// saved profile is structurally incomplete, which the caller treats as the
    /// typed-decode fallback.
    private struct DoctorProfileEnvelope: Decodable {
        var profile: RepoEnvironmentProfile
    }

    /// Record the repository's declared checks and convention files, derived by
    /// the shared Harn profile, in `.burin/environment-profile.json`. Every
    /// agent session's bootstrap reads them from there, on every surface.
    ///
    /// With no saved profile the derived one is written whole. A saved profile
    /// may carry commands edited in the worktree manager, so only the two
    /// learned keys are replaced in its raw JSON; re-encoding it through the
    /// typed model would drop any key this host does not know.
    @discardableResult
    public static func recordRepoChecks(projectRoot: String) -> Bool {
        guard let data = try? runEnvPipeline(
            projectRoot: projectRoot,
            action: "profile",
            extraArgs: [],
            extraInput: [:]
        ),
            let derived = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            derived["checkCommands"] is [Any] else {
            return false
        }
        let path = RepoEnvironmentProfile.path(projectRoot: projectRoot)
        var document = derived
        if let saved = FileManager.default.contents(atPath: path),
           var existing = try? JSONSerialization.jsonObject(with: saved) as? [String: Any],
           existing["schemaVersion"] as? Int == derived["schemaVersion"] as? Int {
            existing["checkCommands"] = derived["checkCommands"]
            existing["conventionFiles"] = derived["conventionFiles"] ?? []
            document = existing
        }
        do {
            try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
            let bytes = try JSONSerialization.data(
                withJSONObject: document,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            try bytes.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Run `workspace/env-readonly.harn` synchronously with `<action> --json <args>`
    /// and return the raw stdout payload (the pipeline prints bare JSON for
    /// `--json` actions through the one-shot result path).
    private static func runEnvPipeline(
        projectRoot rawProjectRoot: String,
        action: String,
        extraArgs: [String],
        extraInput: [String: Any]
    ) throws -> Data {
        // Resolve symlinks (/var -> /private/var on macOS) so the sandbox's
        // workspace root and the pipeline's root string agree; a mismatch
        // makes `harness.fs` writes under the root look out-of-workspace.
        let projectRoot = URL(fileURLWithPath: rawProjectRoot)
            .resolvingSymlinksInPath()
            .path
        let config = HarnVMConfig(
            timeoutSeconds: 60,
            extraEnvironment: HarnVMBridge.runtimeEnvironment(
                projectRoot: projectRoot,
                baseEnvironment: [:]
            )
        )
        guard let binary = HarnVMBridge.findHarnBinary(config: config),
              let resolved = HarnVMBridge.resolvePipeline(
                  named: "workspace/env-readonly",
                  projectRoot: projectRoot
              ) else {
            throw EnvironmentPipelineFailure.harnMissing
        }
        // A bundled pipeline runs from the process's staged package, as
        // every other bridge launch does. Run in place, its host imports
        // compiled only when the bundle happened to sit inside a project
        // whose manifest granted them, which the shipped app never does.
        let stage = try HarnBundledRuntimePackage.shared.stage(pipelineAt: resolved)
        let pipeline = stage.pipelinePath
        let packageRoots = stage.packageRoot.map { ["--read-only-root", $0.path] } ?? []

        // `args` carries the action's flags only; the action itself travels in
        // `subcommand`/`action` (matching the Rust harn_driver envelope, where
        // stray tokens in `args` would be misread as positional values).
        var actionArgs = ["--json"]
        actionArgs.append(contentsOf: extraArgs)

        var input: [String: Any] = [
            "subcommand": action,
            "action": action,
            "args": actionArgs,
            // This bridge consumes the pipeline result from the subprocess's
            // stdout rather than an in-process runtime responder.
            "emit_result_to_stdio": true,
            "project_root": projectRoot,
            "project_path": projectRoot,
            "output_format": "json"
        ]
        for (key, value) in extraInput {
            input[key] = value
        }
        let inputJSON = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)

        let arguments = [
            "run",
            "--timeout", "\(Int(config.timeoutSeconds))s",
            "--read-only-root", projectRoot,
            // Environment probes spawn read-only commands in the inspected
            // project; Harn keeps subprocess roots separate from VM fs roots.
            "--sandbox-read-root", projectRoot
        ] + packageRoots + [
            pipeline,
            "--", action
        ] + actionArgs
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in config.extraEnvironment {
            environment[key] = value
        }
        environment["BURIN_PIPELINE_INPUT_JSON"] = inputJSON
        environment["HARN_PROJECT_ROOT"] = projectRoot
        environment["TERM"] = "dumb"
        let result = try SubprocessDrain.run(
            executable: binary,
            arguments: arguments,
            currentDirectory: projectRoot,
            environment: environment,
            // Harn stops itself after `--timeout`. One that does not answer at all
            // would stay for as long as Burin runs, so it is ended a little later.
            timeout: config.timeoutSeconds + 5,
            standardInput: .inherit
        )
        guard result.exitCode == 0 else {
            // Harn's last line says why it stopped.
            let reason = result.stderr.split(whereSeparator: \.isNewline).last.map(String.init)
            throw EnvironmentPipelineFailure.stopped(reason ?? "exit code \(result.exitCode)")
        }
        let data = result.stdoutData
        // The pipeline prints one JSON value on stdout for --json actions;
        // tolerate any leading non-JSON noise by scanning to the first brace.
        guard let start = data.firstIndex(of: UInt8(ascii: "{")) else { throw EnvironmentPipelineFailure.noAnswer }
        return data.suffix(from: start)
    }
}

enum EnvironmentPipelineFailure: LocalizedError {
    case harnMissing, noAnswer, stopped(String)

    var errorDescription: String? {
        switch self {
        case .harnMissing: "Harn is missing from this copy of Burin."
        case .noAnswer: "Harn gave no readable answer."
        case .stopped(let reason): reason
        }
    }
}

// MARK: - Scan wire shape
//
// File scope rather than nested in `EnvironmentPipeline`: the coding keys make
// a nested decodable three levels deep, which the Swift lint refuses.

private struct ScanEnvelope: Decodable {
    let ok: Bool
    let tools: [ScannedTool]
}

private struct ScannedTool: Decodable {
    let id: String
    let displayName: String
    let category: String
    let status: ScannedStatus
    let installHint: String?
    let installCommand: String?
    let docsURL: String?

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case id, displayName, category, status, installHint, installCommand, docsURL
    }

    func detectedTool() -> DetectedTool {
        DetectedTool(
            id: id,
            displayName: displayName,
            category: ToolCategory(rawValue: category) ?? .runtime,
            status: status.toolStatus(),
            installHint: installHint,
            installCommand: installCommand,
            // The per-platform table is the registry's, and the detector
            // already resolved this host's entry into `installCommand`.
            // Re-deriving it here would be a second resolver.
            installCommands: PlatformInstallCommands(),
            docsURL: docsURL
        )
    }
}

/// Internal rather than private so a test can drive the wire mapping directly.
/// The kind this decodes is the difference between the pane saying a tool is
/// missing and saying it was never checked (bc#8991).
struct ScannedStatus: Decodable {
    let kind: String
    let version: String?
    let path: String?
    let found: String?
    let required: String?
    let reason: String?

    func toolStatus() -> ToolStatus {
        switch kind {
        case "found":
            return .found(version: version ?? "unknown", path: path ?? "")
        case "never_answered":
            return .neverAnswered(reason: reason ?? "the check never answered")
        case "version_mismatch":
            return .versionMismatch(found: found ?? "?", required: required ?? "?")
        default:
            return .notFound
        }
    }
}
