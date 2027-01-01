//
//  LightweightPipelineRunner.swift
//  BurinCore
//
//  Runs a lightweight Harn pipeline (single-turn LLM call) and captures the result.
//  Used by IDE features like code review, inline edit, pair review, summarizer
//  that need one prompt → one response without the full agent loop.
//

import Foundation

public final class LightweightPipelineRunner {
    /// Semantic pipeline work is not a latency assertion. Callers that need a
    /// shorter product deadline must opt in explicitly instead of redefining
    /// the reusable runner's liveness budget.
    public static let defaultTimeout: TimeInterval = 120

    private let projectRoot: String
    private let extraEnvironment: [String: String]
    private let toolExecutor: CoreToolExecutor?
    private let scanResult: ScanResult?
    private let lspManager: (any LSPRPCManaging)?
    private let warningSink: (@Sendable (String) -> Void)?
    private let dryRun: Bool
    private let secretProvider: (any SecretProvider)?
    private let workspaceTrust: WorkspaceTrustLevel?
    private let spendingLimits: AgentSettings.SpendingLimits
    private let extraWriteRoots: [String]

    public init(
        projectRoot: String,
        extraEnvironment: [String: String] = [:],
        toolExecutor: CoreToolExecutor? = nil,
        scanResult: ScanResult? = nil,
        lspManager: (any LSPRPCManaging)? = nil,
        secretProvider: (any SecretProvider)? = nil,
        workspaceTrust: WorkspaceTrustLevel? = nil,
        spendingLimits: AgentSettings.SpendingLimits = .init(),
        dryRun: Bool = false,
        extraWriteRoots: [String] = [],
        warningSink: (@Sendable (String) -> Void)? = nil
    ) {
        self.projectRoot = projectRoot
        self.extraWriteRoots = extraWriteRoots
        self.extraEnvironment = extraEnvironment
        self.toolExecutor = toolExecutor
        self.scanResult = scanResult
        self.lspManager = lspManager
        self.secretProvider = secretProvider
        self.workspaceTrust = workspaceTrust
        self.spendingLimits = spendingLimits
        self.dryRun = dryRun
        self.warningSink = warningSink
    }

    /// Run a named pipeline with custom host callbacks and return the text result.
    /// The pipeline returns text through the bundled `host_set_result` adapter.
    /// Throws setup and execution failures; nil means no result was captured.
    public func run(
        pipeline: String,
        input: HarnValue? = nil,
        callbacks: [String: @Sendable ([String: HarnValue]) async throws -> HarnValue] = [:],
        timeout: TimeInterval = LightweightPipelineRunner.defaultTimeout
    ) async throws -> String? {
        // Read before the pipeline is chosen, because a trusted folder can have its own.
        let trustedProject = WorkspaceTrustStore.shared.trustedProject(containing: projectRoot)
        guard let pipelinePath = HarnVMBridge.resolvePipeline(
            named: pipeline,
            projectRoot: projectRoot,
            workspaceTrust: workspaceTrust ?? (trustedProject == nil ? .untrusted : nil)
        ) else {
            writeToStandardError("[LightweightPipeline] \(pipeline).harn not found\n")
            throw HarnVMError.pipelineNotFound(pipeline)
        }
        return try await run(
            pipelinePath: pipelinePath,
            pipelineName: pipeline,
            input: input,
            callbacks: callbacks,
            timeout: timeout,
            trustedProject: trustedProject
        )
    }

    /// Run an explicit pipeline file path. Used for generated one-shot hostlib
    /// adapters that are valid only in an ACP VM with hostlib installed.
    public func run(
        pipelinePath: String,
        pipelineName: String,
        input: HarnValue? = nil,
        callbacks: [String: @Sendable ([String: HarnValue]) async throws -> HarnValue] = [:],
        timeout: TimeInterval = LightweightPipelineRunner.defaultTimeout
    ) async throws -> String? {
        try await run(
            pipelinePath: pipelinePath,
            pipelineName: pipelineName,
            input: input,
            callbacks: callbacks,
            timeout: timeout,
            trustedProject: WorkspaceTrustStore.shared.trustedProject(containing: projectRoot)
        )
    }

    /// With `trustedProject`, the run ends when that project is no longer trusted.
    private func run( // swiftlint:disable:this function_parameter_count
        pipelinePath: String,
        pipelineName: String,
        input: HarnValue?,
        callbacks: [String: @Sendable ([String: HarnValue]) async throws -> HarnValue],
        timeout: TimeInterval,
        trustedProject: String?
    ) async throws -> String? {
        try Task.checkCancellation()
        try refuseWithoutRuntime(for: pipelinePath, named: pipelineName)
        let runtimeEnvironment = HarnVMBridge.runtimeEnvironment(
            projectRoot: projectRoot,
            baseEnvironment: extraEnvironment
        )
        let vmConfig = HarnVMConfig(
            timeoutSeconds: timeout,
            extraEnvironment: runtimeEnvironment,
            sessionEnvironmentPolicy: extraEnvironment.isEmpty
                ? .inherited
                : .granting(environmentVariables: runtimeEnvironment.keys),
            spendingLimits: spendingLimits,
            extraWriteRoots: extraWriteRoots,
            folderIsTrusted: trustedProject == nil ? false : nil
        )

        guard let binaryPath = HarnVMBridge.findHarnBinary(config: vmConfig) else {
            writeToStandardError("[LightweightPipeline] Harn VM binary not found\n")
            throw HarnVMError.binaryNotFound
        }

        let ctx = makeContext(task: pipelineName)
        let env = makeEnvironment()
        let del = LightweightDelegate(warningSink: warningSink)
        let resultSettlement = HarnAgentTurn.ResultSettlement()
        ctx.hostCallbacks = makeHostCallbacks(
            input: input,
            callbacks: callbacks,
            resultSettlement: resultSettlement
        )
        let pipelineBridge = HarnPipelineBridge(
            agentDelegate: del,
            startTime: Date(),
            workspaceAnchorProjectRoot: projectRoot
        )
        let turn = HarnAgentTurn(binaryPath: binaryPath, config: vmConfig)
        let bridge = turn.bridge
        let hostServer = HarnHostServer(
            context: ctx,
            environment: env,
            delegate: del,
            pipelineBridge: pipelineBridge
        )
        hostServer.attach(to: bridge)

        do {
            // A caller that cancels its task (a caption request for a row that
            // scrolled away, a closed panel) must stop the VM now instead of
            // leaving it running until the timeout.
            let receipt = try await withTaskCancellationHandler {
                try await turn.run(.init(
                    pipelinePath: pipelinePath,
                    task: pipelineName,
                    projectRoot: projectRoot,
                    resultSettlement: resultSettlement
                ), whileTrusted: trustedProject)
            } onCancel: {
                turn.cancel()
            }
            MetadataStorage.shared.invalidate(projectRoot: projectRoot)
            return receipt.hostResult?.asString
        } catch HarnVMError.trustTakenAway {
            MetadataStorage.shared.invalidate(projectRoot: projectRoot)
            throw HarnVMError.trustTakenAway
        } catch where Task.isCancelled {
            turn.cancel()
            _ = await bridge.waitForExit(timeout: 5)
            MetadataStorage.shared.invalidate(projectRoot: projectRoot)
            throw CancellationError()
        } catch {
            warningSink?("\(pipelineName) failed: \(error.localizedDescription)")
            writeToStandardError("[LightweightPipeline] \(pipelineName) failed: \(error.localizedDescription)\n")
            MetadataStorage.shared.invalidate(projectRoot: projectRoot)
            throw error
        }
    }

    /// Refuse before building a VM, host server and callback registry the
    /// staging step is certain to throw away. Without this every feature
    /// that polls a pipeline re-pays full setup on each attempt and reports
    /// the same unactionable failure.
    private func refuseWithoutRuntime(for pipelinePath: String, named name: String) throws {
        if HarnVMBridge.bundledRuntimeIsMissing(forPipelineAt: pipelinePath) {
            let notice = HarnPromptFailureNotice.message(for: .bundledRuntimeMissing)
                ?? HarnVMError.bundledRuntimeMissing.localizedDescription
            warningSink?(notice)
            writeToStandardError("[LightweightPipeline] \(name) skipped: \(notice)\n")
            throw HarnVMError.bundledRuntimeMissing
        }
    }

    private func makeContext(task: String) -> AgentContext {
        let ctx = AgentContext(projectRoot: projectRoot, task: task)
        ctx.isDryRun = dryRun
        ctx.scanResult = scanResult
        ctx.secretProvider = secretProvider
        ctx.directoryMetadata = DirectoryMetadataStore.load(from: projectRoot)
        let metadataManager = MetadataManager(projectRoot: projectRoot)
        metadataManager.metadataStore = ctx.directoryMetadata ?? DirectoryMetadataStore()
        ctx.metadataManager = metadataManager
        return ctx
    }

    private func makeEnvironment() -> MinimalAgentEnvironment {
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        env.toolExecutor = toolExecutor
        env.scanResult = scanResult
        env.lspManager = lspManager
        return env
    }

    private func makeHostCallbacks(
        input: HarnValue?,
        callbacks: [String: @Sendable ([String: HarnValue]) async throws -> HarnValue],
        resultSettlement: HarnAgentTurn.ResultSettlement
    ) -> HostCallbackRegistry {
        let registry = HostCallbackRegistry()
        registry.register("host.runtime.set_result") { [weak self] (args: [String: HarnValue]) async throws -> HarnValue in
            let text = args["text"]?.asString ?? ""
            if ProcessInfo.processInfo.environment["BURIN_VERBOSE_STARTUP"] == "1",
               let warningSink = self?.warningSink {
                warningSink("LIGHTWEIGHT_RESULT_CAPTURED: \(text.prefix(120))")
            }
            resultSettlement.capture(.string(text))
            return .bool(true)
        }
        let pipelineInput = PermissionPolicyStore(projectRoot: projectRoot, workspaceTrust: workspaceTrust)
            .addingPathRules(to: input)
        registry.register("host.runtime.pipeline_input") { _ in pipelineInput }
        for (name, handler) in callbacks {
            registry.register(name, handler)
        }
        return registry
    }

}

private final class LightweightDelegate: AgentDelegate {
    private let warningSink: (@Sendable (String) -> Void)?

    init(warningSink: (@Sendable (String) -> Void)? = nil) {
        self.warningSink = warningSink
    }

    func agentDidReceiveWarning(_ message: String) {
        warningSink?(message)
    }

    func agentDidFail(error: String) {
        warningSink?("Lightweight pipeline failed: \(error)")
    }
}
