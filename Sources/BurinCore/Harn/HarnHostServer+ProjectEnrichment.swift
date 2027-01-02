//
//  HarnHostServer+ProjectEnrichment.swift
//  BurinCore
//
//  Raw enrichment primitives: content hashing, skill generation, nested pipeline spawning.
//  Enrichment target detection and entry point heuristics moved to lib/host/enrichment-strategy.harn.
//

import Foundation

extension HarnHostServer {

    func handleComputeContentHash(_ args: [ACPValue]) -> ACPValue {
        let dir = args.first?.stringValue ?? ""
        let fullDir = HarnHostServer.resolvePath(dir, root: environment.projectRoot)
        let hash = MetadataManager.computeContentHash(directory: fullDir)
        return .string(hash)
    }

    func handleGenerateSkills() async -> ACPValue {
        MetadataStorage.shared.invalidateCache(for: environment.projectRoot)
        if let fresh = DirectoryMetadataStore.load(from: environment.projectRoot) {
            context.directoryMetadata = fresh
        }
        let generator = ContextDigestGenerator(projectRoot: environment.projectRoot)
        let digests = await generator.generateContextDigests(
            metadataStore: context.directoryMetadata,
            behaviorNotes: [:],
            scanResult: environment.scanResult
        )
        await emitCurrentContextDigestReminders()
        return .int(digests.count)
    }

    func emitCurrentContextDigestReminders() async {
        // Same budget-capped selection (B7, #2288) the agent-loop injection sites
        // use, so mid-session regenerated digests are injected through the
        // identical Harn `infra/digest-budget` policy rather than the legacy
        // unbounded push-all.
        let reminders = await ContextDigestReminderBuilder.budgetedReminders(
            projectRoot: environment.projectRoot,
            extraEnvironment: context.config?.extraEnvironment ?? [:],
            scanResult: environment.scanResult
        )
        for reminder in reminders {
            _ = sendReminder(reminder)
        }
    }

    func handleGenerateTemplates() async -> ACPValue {
        guard let scanResult = environment.scanResult else {
            return .int(0)
        }

        let library = TemplateLibrary(projectRoot: environment.projectRoot)
        let discovery = TemplateDiscovery(
            projectRoot: environment.projectRoot,
            provider: environment.provider
        )
        await discovery.discover(
            scanResult: scanResult,
            library: library,
            mode: environment.provider == nil ? .deterministicOnly : .full
        )
        try? library.save()
        context.templateLibrary = library
        return .int(library.manifest.templates.count)
    }

    func handleRunPipeline(_ args: [ACPValue]) async -> ACPValue {
        let pipelineName = args.first?.stringValue ?? ""
        guard !pipelineName.isEmpty else { return .null }

        let trustedProject = WorkspaceTrustStore.shared.trustedProject(containing: environment.projectRoot)
        guard let pipelinePath = HarnVMBridge.resolvePipeline(
            named: pipelineName, projectRoot: environment.projectRoot,
            workspaceTrust: trustedProject == nil ? .untrusted : nil
        ) else {
            writeToStandardError("[builtin_call] run_pipeline: '\(pipelineName)' not found\n")
            return .null
        }

        let extraEnv = HarnVMBridge.runtimeEnvironment(
            projectRoot: environment.projectRoot,
            baseEnvironment: context.config?.extraEnvironment ?? [:]
        )
        let elapsed = Date().timeIntervalSince(context.startTime)
        let remainingBudget = max(5, Int(context.maxDurationSeconds - elapsed - 2))
        let vmConfig = HarnVMConfig(
            timeoutSeconds: TimeInterval(remainingBudget),
            extraEnvironment: extraEnv,
            folderIsTrusted: trustedProject == nil ? false : nil
        )
        guard let binaryPath = HarnVMBridge.findHarnBinary(config: vmConfig) else {
            writeToStandardError("[builtin_call] run_pipeline: harn binary not found\n")
            return .null
        }

        let bridge = HarnPipelineBridge(
            agentDelegate: delegate,
            startTime: Date(),
            workspaceAnchorProjectRoot: context.projectRoot
        )
        let turn = HarnAgentTurn(binaryPath: binaryPath, config: vmConfig)
        let vmBridge = turn.bridge
        vmBridge.turnAdmission.belongs(to: HostRequest.isWanted)
        let resultSettlement = HarnAgentTurn.ResultSettlement()
        let childContext = AgentContext(
            projectRoot: context.projectRoot,
            task: context.task,
            taskType: context.taskType,
            startTime: context.startTime
        )
        childContext.scanResult = context.scanResult
        childContext.templateLibrary = context.templateLibrary
        childContext.structuralHints = context.structuralHints
        childContext.preReadFiles = context.preReadFiles
        childContext.directoryMetadata = context.directoryMetadata
        childContext.metadataManager = context.metadataManager
        childContext.config = context.config
        childContext.secretProvider = context.secretProvider
        childContext.isDryRun = context.isDryRun

        let childCallbacks = HostCallbackRegistry()
        childCallbacks.register("host.runtime.set_result") { args in
            resultSettlement.capture(.dict(args))
            return .bool(true)
        }
        childContext.hostCallbacks = childCallbacks
        let hostServer = HarnHostServer(
            context: childContext, environment: environment,
            delegate: delegate, pipelineBridge: bridge
        )
        hostServer.attach(to: vmBridge)

        guard HostRequest.refusal == nil else { return .null }
        do {
            let receipt = try await turn.run(.init(
                pipelinePath: pipelinePath,
                task: context.task,
                projectRoot: environment.projectRoot,
                resultSettlement: resultSettlement
            ), whileTrusted: trustedProject)
            let completed = receipt.hostResult != nil
            if !receipt.completedNaturally && !completed {
                let stderr = vmBridge.stderrOutput
                writeToStandardError("[builtin_call] run_pipeline '\(pipelineName)' failed: \(stderr.prefix(200))\n")
            }
            return .bool(receipt.completedNaturally || completed)
        } catch {
            writeToStandardError("[builtin_call] run_pipeline error: \(error.localizedDescription)\n")
            return .null
        }
    }
}
