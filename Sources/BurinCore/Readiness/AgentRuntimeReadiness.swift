//
//  AgentRuntimeReadiness.swift
//  BurinCore
//
//  Readiness check for Burin's bundled Harn runtime package projection.
//

import Foundation

/// Answers whether Burin's bundled Harn runtime package tree is intact, before
/// a turn depends on it.
///
/// Burin ships a projection of a resolved Harn package closure: a manifest, the
/// lock it resolved to, and the materialized packages. Until now the only thing
/// that looked at it was a three-way `fileExists` — so a projection torn by an
/// interrupted setup, or one whose lock predates a dependency the manifest
/// added, passed and then died inside the VM mid-turn.
///
/// The validators that see those failures already exist and belong to Harn, and
/// it takes two of them because the projection has two halves that tear
/// independently:
///
/// - `harn package doctor` re-walks every locked package's content hash and
///   re-checks the lock against the manifest. It owns the materialized package
///   state — the half an interrupted setup tore.
/// - `harn check --host-capabilities` resolves the pipeline tree's imports. It
///   owns the shipped `.harn` modules, and it is the only one of the two that
///   sees a module missing from that tree: measured against a real projection
///   with `pipelines/lib/runtime/reflection.harn` deleted, `package doctor`
///   exits 0 with `ok: true` and zero diagnostics while `check` reports
///   `HARN-MOD-001: unresolved import`. The capabilities file is not optional —
///   without it the same run drowns in spurious `HARN-CAP-005` for host
///   operations Burin does implement.
///
/// This check runs both against the projection the turn will use and translates
/// their verdicts — never their vocabulary — into one product remedy.
public actor AgentRuntimeReadiness: ReadinessCheck {
    public static let shared = AgentRuntimeReadiness()

    /// One blocking assessment. Injected whole so the actor never has to carry
    /// a `Bundle` or `FileManager` across an isolation boundary.
    public typealias Probe = @Sendable () -> ReadinessOutcome

    private let probe: Probe
    /// Project-open and pre-turn refreshes can overlap. They must observe one
    /// immutable bundled projection through one validator run, not duplicate
    /// its staging and subprocess work.
    private var inFlight: Task<ReadinessOutcome, Never>?
    /// Only a healthy verdict is cached. A blocked verdict is re-derived on
    /// every ask so a user who runs the repair and retries is not told to run
    /// it again.
    private var healthy = false

    public nonisolated var id: ReadinessCheckID { .agentRuntime }

    private static let logger = BurinLogger(subsystem: "com.burin.core", category: "readiness")

    public init(probe: @escaping Probe = AgentRuntimeReadiness.bundledProbe) {
        self.probe = probe
    }

    public static let bundledProbe: Probe = {
        assess(
            bundle: BurinCoreResources.bundle,
            fileManager: .default,
            doctor: runPackageDoctor,
            pipelineTree: runPipelineTreeCheck
        )
    }

    public func evaluate() async -> ReadinessOutcome {
        if healthy { return .ok }
        if let inFlight { return await inFlight.value }
        let probe = self.probe
        let task = Task.detached(priority: .utility) { probe() }
        inFlight = task
        let outcome = await task.value
        inFlight = nil
        if case .ok = outcome { healthy = true }
        return outcome
    }

    // MARK: - Assessment

    /// The whole check, synchronous and injectable. Tests drive this directly:
    /// it is the seam that owns "stage the projection, ask each validator,
    /// translate the verdict".
    ///
    /// The two legs are ordered cheapest-first and short-circuit: there is no
    /// value in also reporting a torn pipeline tree to a user whose packages
    /// are already torn, because the remedy is the same one either way.
    public static func assess(
        bundle: Bundle,
        fileManager: FileManager,
        doctor: @Sendable (_ workingDirectory: String) -> DoctorResult,
        stage: TreeStager = AgentRuntimeReadiness.stageBundledTree,
        pipelineTree: @Sendable (_ entryPipeline: String, _ hostCapabilities: String) -> PipelineTreeResult
    ) -> ReadinessOutcome {
        if let blocked = assessMaterializedPackages(
            bundle: bundle,
            fileManager: fileManager,
            doctor: doctor
        ) {
            return blocked
        }
        return assessPipelineTree(
            bundle: bundle,
            fileManager: fileManager,
            stage: stage,
            pipelineTree: pipelineTree
        )
    }

    /// A pipeline tree inside a real Harn package boundary, and the way to
    /// remove it again.
    public struct StagedTree: Sendable {
        public let packageRoot: URL
        public let cleanup: @Sendable () -> Void

        public init(packageRoot: URL, cleanup: @escaping @Sendable () -> Void) {
            self.packageRoot = packageRoot
            self.cleanup = cleanup
        }
    }

    /// Injected like the two validators, and for the same reason: the real
    /// stager reads `BurinCoreResources.bundle` directly, so a test that
    /// injected only a fixture bundle would silently stage the shipped tree
    /// instead — and the leg would report on a projection the test never built.
    public typealias TreeStager = @Sendable (_ entryPipeline: String) -> StagedTree?

    /// Production staging: the same boundary a real turn runs inside.
    public static let stageBundledTree: TreeStager = { entryPipeline in
        guard let staged = try? HarnVMBridge.stageBundledPipeline(at: entryPipeline),
              let packageRoot = staged.packageRoot else {
            return nil
        }
        return StagedTree(packageRoot: packageRoot) {
            staged.cleanup(fileManager: .default)
        }
    }

    /// Leg one: the materialized package state, as `harn package doctor` sees
    /// it. Returns nil when this leg has nothing to say.
    private static func assessMaterializedPackages(
        bundle: Bundle,
        fileManager: FileManager,
        doctor: @Sendable (_ workingDirectory: String) -> DoctorResult
    ) -> ReadinessOutcome? {
        let staged: HarnConnectorRuntimePackage
        do {
            staged = try HarnConnectorRuntimePackage.prepareBundledProjection(
                bundle: bundle,
                fileManager: fileManager
            )
        } catch HarnConnectorRuntimePackageError.bundledResourcesUnavailable {
            // Not a bundled-runtime build. There is no projection to assert.
            return .ok
        } catch HarnConnectorRuntimePackageError.bundledPackageIncomplete {
            return .blocked(Self.notInstalledBlocker)
        } catch {
            // The probe could not stage a copy — a temporary-directory problem,
            // not a verdict about the runtime. Fail open rather than invent a
            // blocker the user cannot act on.
            logger.warning("readiness probe could not stage the runtime projection: \(error.localizedDescription)")
            return .ok
        }
        defer { staged.cleanup() }

        switch doctor(staged.workingDirectory.path) {
        case .healthy:
            return nil
        case .unhealthy(let diagnostic):
            return .blocked(Self.packagesTornBlocker(diagnostic: diagnostic))
        case .runtimeMissing:
            return .blocked(Self.notInstalledBlocker)
        case .inconclusive(let detail):
            logger.warning("readiness probe could not read a package verdict: \(detail)")
            return nil
        }
    }

    /// Leg two: the shipped pipeline tree, as `harn check` resolves it.
    ///
    /// Runs inside a staged package boundary, not against the resource tree in
    /// place. That is not an optimization detail — it is what makes the leg
    /// mean anything in a shipped app.
    ///
    /// Harn resolves a package root by walking ancestors for a `harn.toml`, and
    /// the resource tree deliberately has none: `stageBundledPipeline` exists
    /// precisely so a bundled pipeline gets a boundary "without placing a
    /// nested `harn.toml` in Burin's source tree". Checked in place, an
    /// installed app therefore has no project root above its pipelines, and
    /// `@prompts/...` assets plus the imports that reach them fail to resolve.
    /// Measured on a resource tree with no manifest above it: 16 `HARN-IMP-001`
    /// and 3 `HARN-MOD-001` on a projection that is completely intact. The
    /// classifier reads `HARN-MOD-001` as torn, so the gate did not fail open —
    /// it blocked every turn and told the user to re-run setup for a runtime
    /// that was never broken.
    ///
    /// A development checkout hides this, because the repo's own root
    /// `harn.toml` is found by walking up out of `.build`. It could only appear
    /// once the app was installed somewhere else.
    private static func assessPipelineTree(
        bundle: Bundle,
        fileManager: FileManager,
        stage: TreeStager,
        pipelineTree: @Sendable (_ entryPipeline: String, _ hostCapabilities: String) -> PipelineTreeResult
    ) -> ReadinessOutcome {
        guard let resources = bundle.resourceURL else { return .ok }
        let entry = resources
            .appendingPathComponent("pipelines", isDirectory: true)
            .appendingPathComponent(canonicalEntryPipeline)
        guard let capabilities = bundle.url(
            forResource: "harn-static-check-capabilities",
            withExtension: "json"
        ) else {
            // Without the capability surface every host call reads as unknown,
            // so the run would report failures Burin does implement. Refusing
            // to run it is the honest outcome; blocking on it would not be.
            logger.warning("readiness probe found no host-capability surface to check the pipeline tree against")
            return .ok
        }
        guard fileManager.fileExists(atPath: entry.path) else {
            // The entry every first turn resolves to is itself missing. The
            // remedy matches the torn-tree case, but the finding does not:
            // "the tree exists and an import inside it dangles" and "there is
            // no tree to enter" are different things to have discovered, and a
            // consumer branching on the cause should not have to disambiguate
            // them from the diagnostic string.
            return .blocked(
                Self.entryPipelineUnresolvedBlocker(
                    diagnostic: "missing entry pipeline pipelines/\(canonicalEntryPipeline)"
                )
            )
        }

        guard let staged = stage(entry.path) else {
            // A staging failure is a temporary-directory problem, not a verdict
            // about the runtime. Fail open rather than invent a blocker the
            // user cannot act on, matching the packages leg.
            logger.warning("readiness probe could not stage the pipeline tree")
            return .ok
        }
        defer { staged.cleanup() }
        let packageRoot = staged.packageRoot

        let modeDirectory = packageRoot
            .appendingPathComponent("pipelines", isDirectory: true)
            .appendingPathComponent("mode", isDirectory: true)
            .path
        switch pipelineTree(modeDirectory, capabilities.path) {
        case .intact:
            return .ok
        case .torn(let diagnostic):
            return .blocked(Self.pipelineTreeTornBlocker(diagnostic: diagnostic))
        case .runtimeMissing:
            return .blocked(Self.notInstalledBlocker)
        case .inconclusive(let detail):
            logger.warning("readiness probe could not read a pipeline-tree verdict: \(detail)")
            return .ok
        }
    }

    /// The pipeline a first turn resolves to in every chat mode but research,
    /// and the root of the import graph that covers the shared library.
    static let canonicalEntryPipeline = "mode/auto.harn"

    // MARK: - Product wording

    /// Every error-severity diagnostic has the same user action — the shipped
    /// projection does not match what it was built from, and only re-running
    /// setup can produce a matching one. Burin therefore keeps one remedy and
    /// carries Harn's own classification as trace detail, instead of mirroring
    /// Harn's diagnostic codes into a second table that drifts.
    private static func packagesTornBlocker(diagnostic: String?) -> ReadinessBlocker {
        ReadinessBlocker(
            cause: .materializedPackagesTorn,
            summary: "Burin's agent runtime is incomplete, so a task would stop partway through.",
            remedy: HarnPromptFailureNotice.runtimeSetupRemedy,
            diagnostic: diagnostic
        )
    }

    /// Same sentence as the packages case on purpose. The two legs find
    /// different tears and report different causes, but a user has exactly one
    /// action either way, and telling them which half of a projection they have
    /// never heard of is torn would be jargon, not help.
    private static func pipelineTreeTornBlocker(diagnostic: String?) -> ReadinessBlocker {
        ReadinessBlocker(
            cause: .pipelineTreeTorn,
            summary: "Burin's agent runtime is incomplete, so a task would stop partway through.",
            remedy: HarnPromptFailureNotice.runtimeSetupRemedy,
            diagnostic: diagnostic
        )
    }

    /// Same sentence and same remedy as the torn-tree case, different cause.
    /// The user action does not change; what was found does.
    private static func entryPipelineUnresolvedBlocker(diagnostic: String?) -> ReadinessBlocker {
        ReadinessBlocker(
            cause: .entryPipelineUnresolved,
            summary: "Burin's agent runtime is incomplete, so a task would stop partway through.",
            remedy: HarnPromptFailureNotice.runtimeSetupRemedy,
            diagnostic: diagnostic
        )
    }

    private static var notInstalledBlocker: ReadinessBlocker {
        ReadinessBlocker(
            cause: .agentRuntimeNotInstalled,
            summary: "Burin's agent runtime is not installed in this build.",
            remedy: HarnPromptFailureNotice.runtimeSetupRemedy,
            diagnostic: nil
        )
    }

    // MARK: - Running the owning validator

    public enum DoctorResult: Sendable, Equatable {
        case healthy
        /// Harn reported at least one error-severity diagnostic. The payload is
        /// Harn's own wording, for the trace surface.
        case unhealthy(diagnostic: String?)
        /// No Harn binary to ask.
        case runtimeMissing
        /// The validator could not be run or its report could not be read.
        case inconclusive(String)
    }

    public static let runPackageDoctor: @Sendable (_ workingDirectory: String) -> DoctorResult = { workingDirectory in
        guard let binary = HarnVMBridge.findHarnBinary(config: HarnVMConfig()) else {
            return .runtimeMissing
        }
        let result: SubprocessDrainResult
        do {
            result = try SubprocessDrain.run(
                executable: binary,
                arguments: ["package", "doctor", "--json"],
                currentDirectory: workingDirectory,
                environment: ProcessInfo.processInfo.environment,
                timeout: 30,
                drainQueueLabel: "burin.readiness.package-doctor"
            )
        } catch {
            return .inconclusive(error.localizedDescription)
        }
        guard let data = result.stdout.data(using: .utf8),
              let report = try? JSONDecoder().decode(PackageDoctorReport.self, from: data) else {
            return .inconclusive("package doctor exited \(result.exitCode) without a readable report")
        }
        guard !report.ok else { return .healthy }
        return .unhealthy(diagnostic: report.firstErrorDetail)
    }

    public enum PipelineTreeResult: Sendable, Equatable {
        case intact
        /// A module the tree imports could not be resolved. The payload is
        /// Harn's own wording, for the trace surface.
        case torn(diagnostic: String?)
        /// No Harn binary to ask.
        case runtimeMissing
        /// The validator could not be run, or failed for a reason that is not a
        /// torn tree.
        case inconclusive(String)
    }

    /// Harn's code for an import that resolves to nothing. It is the one
    /// failure this leg claims to detect.
    private static let unresolvedImportCode = "HARN-MOD-001"

    public static let runPipelineTreeCheck: @Sendable (
        _ pipelineTarget: String,
        _ hostCapabilities: String
    ) -> PipelineTreeResult = { pipelineTarget, hostCapabilities in
        guard let binary = HarnVMBridge.findHarnBinary(config: HarnVMConfig()) else {
            return .runtimeMissing
        }
        let result: SubprocessDrainResult
        do {
            result = try SubprocessDrain.run(
                executable: binary,
                arguments: ["check", "--host-capabilities", hostCapabilities, pipelineTarget],
                currentDirectory: (pipelineTarget as NSString).deletingLastPathComponent,
                environment: ProcessInfo.processInfo.environment,
                timeout: 60,
                drainQueueLabel: "burin.readiness.pipeline-check"
            )
        } catch {
            return .inconclusive(error.localizedDescription)
        }
        return classifyPipelineCheck(exitCode: result.exitCode, output: result.combinedOutput)
    }

    /// Reads one `harn check` run. Separated from running it so the classifier
    /// can be pinned against real captured output.
    ///
    /// A non-zero exit is not on its own a torn tree: a Harn/runtime version
    /// skew, a new diagnostic class, or a genuine type error in a shipped module
    /// all land here too, and none of them is fixed by re-running setup.
    /// Blocking every turn on any of them would be a readiness gate that breaks
    /// the product it protects, so this claims only the failure it was built to
    /// see and reports the rest as inconclusive.
    static func classifyPipelineCheck(exitCode: Int32, output: String) -> PipelineTreeResult {
        guard exitCode != 0 else { return .intact }
        guard output.contains(unresolvedImportCode) else {
            return .inconclusive("pipeline check exited \(exitCode) without \(unresolvedImportCode)")
        }
        let firstLine = output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first { $0.contains(unresolvedImportCode) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return .torn(diagnostic: firstLine)
    }

}

/// The subset of `harn package doctor --json` this check reads. Decoding ignores
/// the rest, so Harn adding fields or diagnostic codes does not require a Burin
/// change.
private struct PackageDoctorReport: Decodable {
    let ok: Bool
    let diagnostics: [PackageDoctorDiagnostic]

    /// Harn's own wording for the first blocking diagnostic, kept intact for the
    /// trace surface.
    var firstErrorDetail: String? {
        guard let first = diagnostics.first(where: { $0.severity == "error" }) else { return nil }
        guard let help = first.help else { return "\(first.code): \(first.message)" }
        return "\(first.code): \(first.message) — \(help)"
    }
}

private struct PackageDoctorDiagnostic: Decodable {
    let severity: String
    let code: String
    let message: String
    let help: String?
}
