//
//  FirstRunGauntlet+RuntimeStages.swift
//  BurinCore
//
//  The setup stages: is there a runtime, and is the projection it will run
//  from actually whole.
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension FirstRunGauntlet {

    // MARK: - Stage 1: harn binary

    /// Resolve the runtime binary through the production search order and prove
    /// it executes.
    ///
    /// Existence is not enough: a truncated download, a quarantined binary, or
    /// one built for the wrong architecture all resolve fine and then fail at
    /// session time, which is precisely the class of defect this gauntlet is
    /// meant to move earlier.
    func probeHarnBinary(context: inout FirstRunGauntletContext) -> StageOutcome {
        let vmConfig = HarnVMConfig(
            binaryPath: options.harnBinaryPath,
            timeoutSeconds: options.turnTimeoutSeconds
        )
        guard let binaryPath = HarnVMBridge.findPreferredHarnBinary(
            config: vmConfig,
            preferGuardNeural: false
        ) else {
            return .fail(
                .harnBinaryNotFound,
                "no harn binary on PATH, in ~/.cargo/bin, or bundled in resources; run ./scripts/fetch-harn.sh"
            )
        }
        context.harnBinaryPath = binaryPath
        // Pin the resolved binary for the whole run. Two later stages build
        // their own `HarnVMConfig()` deep inside BurinCore — the credential
        // broker and `LightweightPipelineRunner` — and neither takes an
        // explicit path, so without this they would re-resolve and could judge
        // a different binary than the one this stage just validated and the
        // report names. `BURIN_HARN_BINARY` is the override those searches
        // already honor.
        setenv("BURIN_HARN_BINARY", binaryPath, 1)

        let version = FirstRunGauntletCommand.run(
            executable: binaryPath,
            arguments: ["--version"],
            timeoutSeconds: 30
        )
        let reported = version.output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Exiting zero is not the check. `BURIN_HARN_BINARY` and the PATH search
        // will happily resolve any executable, and most of them exit zero for
        // `--version` while printing nothing — which would let this stage pass
        // on a binary that is not Harn at all.
        guard version.succeeded, reported.hasPrefix("harn ") else {
            return .fail(
                .harnBinaryDidNotExecute,
                "the resolved binary at \(binaryPath) is not a working harn runtime: "
                    + (version.succeeded
                        ? "`--version` printed \"\(reported.prefix(80))\" instead of a harn version"
                        : FirstRunGauntletCommand.tail(version.output)),
                facts: ["harn_binary_path": binaryPath, "exit_code": String(version.exitCode)]
            )
        }
        context.harnVersion = reported
        return .pass(
            "\(reported) at \(binaryPath)",
            facts: ["harn_binary_path": binaryPath, "harn_version": reported]
        )
    }

    // MARK: - Stage 2: runtime projection

    /// Stage the bundled runtime exactly as a session would, then ask the two
    /// validators that own completeness.
    ///
    /// Both are needed and neither subsumes the other. `harn package doctor`
    /// re-derives each materialized package's content hash against the lock and
    /// so catches a truncated package cache, but it never reads the pipeline
    /// tree — deleting a `pipelines/lib` module leaves it reporting "ok".
    /// `harn check` resolves the entry pipeline's import graph and catches
    /// exactly that, while knowing nothing about package hashes.
    ///
    /// The Swift-side existence check also consults the bundle projection for
    /// packaged skills and resources. It is still blind to lock-content tears
    /// and import-graph holes, which is why this stage still runs
    /// `harn package doctor` and `harn check`.
    func probeRuntimeProjection(context: inout FirstRunGauntletContext) async -> StageOutcome {
        guard let binaryPath = context.harnBinaryPath else {
            return .fail(.gauntletSetupFailed, "stage ran without a resolved harn binary")
        }

        let workspace: FirstRunGauntletWorkspace
        do {
            workspace = try FirstRunGauntletWorkspace(
                projectRoot: options.projectRoot,
                carryPrivacyChoice: liveProviderSmokeRequested,
                fileManager: fileManager
            )
        } catch {
            return .fail(
                .gauntletSetupFailed,
                "could not provision the scratch workspace: \(error.localizedDescription)"
            )
        }
        context.workspace = workspace

        if let notIsolated = scratchHomeIsolationFailure(workspace: workspace) {
            return notIsolated
        }

        guard let entryPipelinePath = HarnVMBridge.resolvePipelineWithFallback(
            named: "mode/auto",
            projectRoot: workspace.projectRoot
        ) else {
            return .fail(
                .entryPipelineUnresolved,
                "mode/auto.harn is not present in the bundled pipelines resource"
            )
        }
        context.entryPipelinePath = entryPipelinePath

        if HarnVMBridge.bundledRuntimeIsMissing(forPipelineAt: entryPipelinePath) {
            return .fail(
                .bundledRuntimeMissing,
                "the bundled Harn runtime projection is absent; run ./scripts/fetch-harn.sh",
                facts: ["entry_pipeline": entryPipelinePath]
            )
        }

        let stage: HarnBundledPipelineStage
        do {
            stage = try HarnVMBridge.stageBundledPipeline(at: entryPipelinePath)
        } catch {
            return .fail(
                .runtimePackageStagingFailed,
                "staging the bundled runtime package failed: \(error.localizedDescription)"
            )
        }
        defer { stage.cleanup(fileManager: fileManager) }

        guard let packageRoot = stage.packageRoot?.path else {
            return .fail(
                .runtimePackageStagingFailed,
                "the bundled pipeline staged without a package boundary, so neither validator can run"
            )
        }

        // Point the validators at what staging actually produced, not at a
        // hardcoded path: a trusted project may supply its own entry pipeline,
        // and checking a different file than the turn will run is not a check.
        if let failure = validateStagedProjection(
            packageRoot: packageRoot,
            stagedEntryPipelinePath: stage.pipelinePath
        ) {
            return failure
        }

        if let failure = await initializeEffectiveCatalog(binaryPath: binaryPath, entryPipelinePath: entryPipelinePath, workspace: workspace) {
            return failure
        }

        return .pass(
            "runtime projection complete (package doctor + entry-pipeline check both clean)",
            facts: [
                "entry_pipeline": entryPipelinePath,
                "harn_binary_path": binaryPath,
                "validators": "harn package doctor,harn check",
                "validator_owner": "AgentRuntimeReadiness",
                "catalog_ready": String(ProviderRegistry.shared.defaultSelectionIdentity != nil),
                "catalog_model_count": String(ProviderRegistry.shared.modelCatalog().count)
            ]
        )
    }

    private func initializeEffectiveCatalog(
        binaryPath: String, entryPipelinePath: String, workspace: FirstRunGauntletWorkspace
    ) async -> StageOutcome? {
        do {
            try await ProviderRegistry.shared.prepareDefaultSelection(
                config: HarnVMConfig(
                    binaryPath: binaryPath,
                    timeoutSeconds: 15,
                    extraEnvironment: baseTurnEnvironment(workspace: workspace)
                ),
                pipelinePath: entryPipelinePath
            )
        } catch {
            return .fail(
                .providerCatalogInitializationFailed,
                "the installed runtime could not initialize its effective model catalog: \(error.localizedDescription)",
                facts: ["entry_pipeline": entryPipelinePath, "catalog_ready": "false"]
            )
        }

        return nil
    }

    /// Prove the scratch home actually took effect, before any stage relies on
    /// it.
    ///
    /// `WorkspaceTrustStore.shared` resolves its file path once, in `init`, and
    /// it is a `static let`: whoever touches it first fixes it for the process.
    /// If anything reached it before the workspace redirected `BURIN_HOME`, the
    /// turn stages would consult the operator's real trust ledger, find the
    /// scratch project untrusted, and report the silently-denied-tool symptom
    /// of bc#6599 as a product defect.
    ///
    /// Returns nil when the scratch home holds, or the failure naming the file
    /// that was actually resolved.
    private func scratchHomeIsolationFailure(
        workspace: FirstRunGauntletWorkspace
    ) -> StageOutcome? {
        let binding = workspace.sharedTrustStoreBinding()
        guard binding.path.hasPrefix(workspace.burinHome + "/"), binding.seesGrant else {
            return .fail(
                .scratchHomeNotIsolated,
                "the process-wide workspace trust store resolved \(binding.path), which is outside "
                    + "this run's scratch home \(workspace.burinHome); it was bound before "
                    + "BURIN_HOME was redirected, so every later stage would measure the "
                    + "operator's real Burin state",
                facts: [
                    "shared_trust_store_path": binding.path,
                    "scratch_burin_home": workspace.burinHome,
                    "shared_store_sees_grant": String(binding.seesGrant)
                ]
            )
        }
        return nil
    }

    /// Ask both completeness validators about a staged package root, returning
    /// the first failure or nil when the projection is whole.
    ///
    /// The validators are `AgentRuntimeReadiness`'s, not this file's. That check
    /// is the pre-turn readiness gate, and it owns the question "what does this
    /// validator's output mean" — it parses `package doctor --json` for an
    /// error-severity diagnostic and pins `harn check` to Harn's `HARN-MOD-001`
    /// unresolved-import code. Re-deriving either rule here produced two
    /// answers to one question: an exit code alone reported a Harn version skew
    /// as a torn tree, and a two-line output tail stood in for Harn's own
    /// wording.
    ///
    /// What differs is the consequence, and that difference is real. The
    /// readiness gate must fail open, because a gate that blocks every turn on
    /// its own confusion breaks the product it protects. A preflight must fail
    /// loud, because a run that could not read a verdict has not established
    /// the projection is whole. So this maps the same typed verdicts to the
    /// opposite policy, in one place, instead of leaving the split implicit in
    /// two copies of the detection.
    private func validateStagedProjection(
        packageRoot: String,
        stagedEntryPipelinePath: String
    ) -> StageOutcome? {
        let doctorVerdict = AgentRuntimeReadiness.runPackageDoctor(packageRoot)
        if let cause = Self.preflightCause(for: doctorVerdict) {
            switch doctorVerdict {
            case .healthy:
                break
            case .unhealthy(let diagnostic):
                return .fail(
                    cause,
                    "harn package doctor rejected the materialized package tree: "
                        + (diagnostic ?? "no error-severity diagnostic was reported"),
                    facts: doctorFacts(verdict: "unhealthy", diagnostic: diagnostic)
                )
            case .runtimeMissing:
                return .fail(
                    cause,
                    "harn package doctor found no runtime to ask, though stage 1 resolved one; "
                        + "the binary went away mid-run or resolves differently for this validator",
                    facts: doctorFacts(verdict: "runtime_missing", diagnostic: nil)
                )
            case .inconclusive(let detail):
                return .fail(
                    cause,
                    "harn package doctor produced no readable verdict, so the materialized package "
                        + "state is unknown: \(detail)",
                    facts: doctorFacts(verdict: "inconclusive", diagnostic: detail)
                )
            }
        }

        guard let capabilities = BurinCoreResources.bundle.url(
            forResource: "harn-static-check-capabilities",
            withExtension: "json"
        ) else {
            return .fail(
                .hostCapabilitySurfaceMissing,
                "harn-static-check-capabilities.json is missing from the resource bundle, so the "
                    + "entry pipeline cannot be checked against the host surface Burin declares"
            )
        }

        let treeVerdict = AgentRuntimeReadiness.runPipelineTreeCheck(
            stagedEntryPipelinePath,
            capabilities.path
        )
        guard let cause = Self.preflightCause(for: treeVerdict) else { return nil }
        switch treeVerdict {
        case .intact:
            return nil
        case .torn(let diagnostic):
            return .fail(
                cause,
                "harn check could not resolve the entry pipeline's import graph: "
                    + (diagnostic ?? "an import resolved to nothing"),
                facts: checkFacts(verdict: "torn", diagnostic: diagnostic)
            )
        case .runtimeMissing:
            return .fail(
                cause,
                "harn check found no runtime to ask, though stage 1 resolved one",
                facts: checkFacts(verdict: "runtime_missing", diagnostic: nil)
            )
        case .inconclusive(let detail):
            // The readiness gate treats this as "not my failure" and allows the
            // turn. A preflight cannot: the tree may be fine or may be broken in
            // a way this leg does not claim to see, and "unknown" is not "whole".
            return .fail(
                cause,
                "harn check failed for a reason this leg does not classify, so the pipeline tree "
                    + "is unverified rather than known-good: \(detail). A capability complaint "
                    + "(HARN-CAP-005) lands here too, and is a setup problem rather than a tear",
                facts: checkFacts(verdict: "inconclusive", diagnostic: detail)
            )
        }
    }

    /// What a preflight calls each pipeline-tree verdict.
    ///
    /// Separated from the message-building switch so the policy itself can be
    /// pinned by a test. The load-bearing row is `.inconclusive`: `harn check`
    /// exits non-zero for reasons that are not a torn tree — a capability
    /// complaint (`HARN-CAP-005`), a version skew, a new diagnostic class — and
    /// reporting any of those as a tear would send an operator to re-run setup
    /// for a problem setup does not fix. It is still a failure here, because a
    /// verdict this surface could not read has not established the tree is whole.
    ///
    /// Returns nil only for the healthy verdict.
    static func preflightCause(
        for verdict: AgentRuntimeReadiness.PipelineTreeResult
    ) -> FirstRunGauntletCause? {
        switch verdict {
        case .intact: return nil
        case .torn: return .pipelineTreeTorn
        case .runtimeMissing: return .harnBinaryNotFound
        case .inconclusive: return .validatorVerdictUnreadable
        }
    }

    /// What a preflight calls each materialized-package verdict. Same split as
    /// the tree verdicts above, for the same reason.
    static func preflightCause(
        for verdict: AgentRuntimeReadiness.DoctorResult
    ) -> FirstRunGauntletCause? {
        switch verdict {
        case .healthy: return nil
        case .unhealthy: return .materializedPackagesTorn
        case .runtimeMissing: return .harnBinaryNotFound
        case .inconclusive: return .validatorVerdictUnreadable
        }
    }

    private func doctorFacts(verdict: String, diagnostic: String?) -> [String: String] {
        var facts = ["validator": "harn package doctor", "validator_verdict": verdict]
        facts["validator_owner"] = "AgentRuntimeReadiness.runPackageDoctor"
        if let diagnostic { facts["validator_diagnostic"] = String(diagnostic.prefix(300)) }
        return facts
    }

    private func checkFacts(verdict: String, diagnostic: String?) -> [String: String] {
        var facts = ["validator": "harn check", "validator_verdict": verdict]
        facts["validator_owner"] = "AgentRuntimeReadiness.runPipelineTreeCheck"
        if let diagnostic { facts["validator_diagnostic"] = String(diagnostic.prefix(300)) }
        return facts
    }
}
