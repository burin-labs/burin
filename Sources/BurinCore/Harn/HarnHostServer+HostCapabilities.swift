//
//  HarnHostServer+HostCapabilities.swift
//  BurinCore
//

import Foundation

extension HarnHostServer {
    typealias HostCapabilityManifest = [String: Set<String>]
    typealias HostInvokeHandler = (ACPValue) async throws -> ACPValue

    // MARK: - Typed host capabilities

    func handleHostCapabilities() -> ACPValue {
        let manifest = runtimeHostCapabilitiesManifest()
        return .object(manifest.mapValues { .array($0.map { .string($0) }) })
    }

    func handleHostHas(params: ACPValue?) -> ACPValue {
        let obj = params?.objectValue
        let arrayArgs = params?.arrayValue ?? []
        let capability = obj?["capability"]?.stringValue
            ?? obj?["name"]?.stringValue
            ?? arrayArgs.first?.stringValue
            ?? ""
        let op = obj?["op"]?.stringValue
            ?? obj?["operation"]?.stringValue
            ?? (arrayArgs.count > 1 ? arrayArgs[1].stringValue : nil)
        let exists = hostOperationExists(capability: capability, op: op)
        return .bool(exists)
    }

    func hostCapabilitiesManifest() -> [String: [String]] {
        runtimeHostCapabilitiesManifest()
    }

    func runtimeHostCapabilitiesManifest() -> [String: [String]] {
        runtimeHostCapabilityManifestSet().mapValues { Array($0).sorted() }
    }

    func runtimeHostCapabilityManifestSet() -> HostCapabilityManifest {
        mergeCapabilityManifests(
            builtinHostCapabilityManifest(),
            callbackHostCapabilityManifest()
        )
    }

    func declaredHostCapabilitiesManifest() -> Result<[String: [String]], DeclaredHostCapabilityManifest.LoadError> {
        DeclaredHostCapabilityManifest.load()
    }

    /// Register no-op fallbacks for declared capabilities that the host
    /// hasn't bound. Keeps the `attach` precondition from firing in host
    /// / test embeddings that don't need every capability, while still
    /// letting the IDE path override with real implementations. Called
    /// from `attach(to:)` right before the precondition runs.
    func registerDefaultOptionalCallbacks() {
        let registry = context.hostCallbacks ?? {
            let fresh = HostCallbackRegistry()
            context.hostCallbacks = fresh
            return fresh
        }()
        // `host.project.skills` — optional SKILL.md catalog. The IDE
        // registers the real implementation in
        // `ConversationManager+AgentLoop.registerSkillCatalogCallback`;
        // everyone else gets an empty list, which Harn's
        // `skill_registry_from_host` treats as "no skills active".
        if registry.get("host.project.skills") == nil {
            registry.register("host.project.skills") { _ in .list([]) }
        }
        // `host.project.mcp_config` — optional MCP runtime descriptors. The
        // app registers the real project-local projection; headless/core
        // embeddings default to no configured servers.
        if registry.get("host.project.mcp_config") == nil {
            registry.register("host.project.mcp_config") { _ in .list([]) }
        }
    }

    func missingDeclaredHostCapabilities(
        declaration: Result<[String: [String]], DeclaredHostCapabilityManifest.LoadError> =
            DeclaredHostCapabilityManifest.load()
    ) -> [String] {
        let declared: [String: [String]]
        switch declaration {
        case .failure(let error):
            return [error.missingCapabilitySentinel]
        case .success(let manifest):
            declared = manifest
        }
        let optional: Set<String>
        switch DeclaredHostCapabilityManifest.loadContract() {
        case .success(let contract): optional = contract.optionalOperations
        case .failure(let error): return [error.missingCapabilitySentinel]
        }
        let runtime = runtimeHostCapabilityManifestSet()
        var missing: [String] = []

        for capability in declared.keys.sorted() {
            let declaredOps = Set(declared[capability] ?? [])
            let runtimeOps = runtime[capability] ?? []
            for op in declaredOps.subtracting(runtimeOps).sorted() {
                let qualified = "\(capability).\(op)"
                if optional.contains(qualified) {
                    continue
                }
                missing.append(qualified)
            }
        }

        return missing
    }

    func hostOperationExists(capability: String, op: String?) -> Bool {
        let manifest = runtimeHostCapabilityManifestSet()
        guard let ops = manifest[capability] else { return false }
        guard let op, !op.isEmpty else { return true }
        return ops.contains(op)
    }

    func normalizedHostCallbackName(_ name: String) -> String {
        if name.hasPrefix("host.") {
            return name
        }
        return "host.\(name)"
    }

    func handleHostInvoke(capability: String, op: String, params: ACPValue) async throws -> ACPValue {
        if let handler = builtinHostHandlers()[capability]?[op] {
            return try await handler(params)
        }
        return try await handleTypedCallback(capability: capability, op: op, params: params)
    }

    func handleTypedCallback(capability: String, op: String, params: ACPValue) async throws -> ACPValue {
        let callbackName = "host.\(capability).\(op)"
        guard let callbacks = context.hostCallbacks,
              let callback = callbacks.get(callbackName) else {
            throw HarnVMError.hostCapabilityUnavailable(callbackName)
        }

        let args = params.objectValue?.mapValues { HarnValue.fromACPValue($0) } ?? [:]
        let startTime = Date().timeIntervalSinceReferenceDate
        let result = try await callback(args)
        let duration = Date().timeIntervalSinceReferenceDate - startTime

        let argsStr = String(args.map { "\($0.key): \($0.value)" }.joined(separator: ", ").prefix(1000))
        let resultStr = String("\(result)".prefix(1000))
        delegate.agentDidPerformHostCall(
            name: "\(capability).\(op)",
            args: argsStr,
            result: resultStr,
            durationSeconds: duration
        )

        return result.toACPValue()
    }

    private func invokeRegisteredHostCallbackIfPresent(
        capability: String,
        op: String,
        params: ACPValue
    ) async throws -> ACPValue? {
        let callbackName = "host.\(capability).\(op)"
        guard let callbacks = context.hostCallbacks,
              callbacks.get(callbackName) != nil else {
            return nil
        }
        return try await handleTypedCallback(capability: capability, op: op, params: params)
    }

    private func defaultRuntimePipelineInput() -> ACPValue {
        guard let config = context.config else {
            return .object([:])
        }

        var payload: [String: HarnValue] = [
            "selected_reasoning_policy": .string("auto"),
            "timeout_seconds": .float(config.maxDurationSeconds),
            "enable_reflection": .bool(config.enableReflection),
            "plan_only": .bool(config.planOnly)
        ]
        if let selectedToolFormat = ProviderRegistry.shared.resolve(modelID: config.selectedModelId)?.toolFormat {
            payload["selected_tool_format"] = .string(selectedToolFormat)
        }

        if let executorModelId = config.executorModelId, !executorModelId.isEmpty {
            payload["executor_model"] = .string(executorModelId)
        }
        if let executorProvider = config.executorProvider, !executorProvider.isEmpty {
            payload["executor_provider"] = .string(executorProvider)
        }
        if let smartModelId = config.smartModelId, !smartModelId.isEmpty {
            payload["smart_model"] = .string(smartModelId)
            payload["smart_reasoning_policy"] = .string("auto")
            if let smartToolFormat = ProviderRegistry.shared.resolve(modelID: smartModelId)?.toolFormat {
                payload["smart_tool_format"] = .string(smartToolFormat)
            }
        }
        if let smartProvider = config.smartProvider, !smartProvider.isEmpty {
            payload["smart_provider"] = .string(smartProvider)
        }
        if let verifyCommand = config.verifyCommand, !verifyCommand.isEmpty {
            payload["verify_command"] = .string(verifyCommand)
        }
        if let contextWindow = config.effectiveSelectedContextWindow() {
            payload["selected_model_context_window"] = .int(contextWindow)
        }
        payload["execution"] = .dict([
            "cwd": .string(environment.projectRoot)
        ])
        let externalActions = ExternalActionEffectivePolicy.load().user
        payload["external_actions"] = .dict([
            "approval_mode": .string(externalActions.approvalMode.rawValue),
            "safety_reviewer": .dict([
                "provider": .string(externalActions.safetyReviewer.provider),
                "model": .string(externalActions.safetyReviewer.model)
            ])
        ])
        return .object(AgentPipelineInput.build(
            task: context.task,
            model: (config.selectedModelId, config.selectedProvider),
            mode: environment.agentMode.rawValue.lowercased(),
            webToolsEnabled: environment.webToolsEnabled,
            dryRun: context.isDryRun,
            fields: payload
        ).mapValues { $0.toACPValue() })
    }

    /// Set the host-owned `user_language` key from this turn's config.
    ///
    /// The reply language is a person's setting the sandboxed pipeline cannot
    /// read, and every Swift route reaches the pipeline through this handler,
    /// so it is set here once and always replaces whatever a route supplied,
    /// as the Rust host does. The IDE's own input callback carried no language,
    /// so a saved Español still got English replies.
    private func withHostOwnedUserLanguage(_ payload: ACPValue) -> ACPValue {
        guard var object = payload.objectValue else { return payload }
        object["user_language"] = context.config
            .flatMap { ConversationLanguage.resolved(from: $0.conversationLanguage).pipelineInputValue }?
            .toACPValue()
        return .object(object)
    }

    /// Say whether a person can answer a question here, whatever the payload says.
    private func withQuestionSurface(_ payload: ACPValue) async -> ACPValue {
        guard var object = payload.objectValue else { return payload }
        object["question_ui_available"] = await .bool(delegate.agentCanAskQuestion())
        return .object(object)
    }

    /// Fill in the host-owned `connected_services` key.
    ///
    /// Which connectors the agent may use is a machine-global host fact — it
    /// comes from Harn's connector registry and `~/.burin/config.json`, both
    /// outside the Harn sandbox — not a per-conversation product fact. Every
    /// Swift host reaches the pipeline through this one handler, so the key is
    /// resolved here instead of in each registered callback. A host that
    /// forgot it used to leave the agent with no connector tools and no sign
    /// that any existed, on every route into the pipeline (bc#6294).
    ///
    /// A payload that already carries the key keeps it: a host that resolved
    /// admission itself stays the authority for its own session.
    private func withHostOwnedConnectedServices(_ payload: ACPValue) async -> ACPValue {
        guard var object = payload.objectValue, object["connected_services"] == nil else {
            return payload
        }
        let projectRoot = environment.projectRoot
        // Ask this session's own harn about its connectors: a run pinned to a
        // specific binary must not have its tool surface decided by a different
        // one found on PATH.
        let vmConfig = HarnVMConfig(binaryPath: context.config?.harnBinaryPath)
        // The registry read shells out to `harn connect status`, so keep it off
        // the cooperative pool that the rest of the turn is running on.
        object["connected_services"] = await Task.detached(priority: .userInitiated) {
            ConnectedServiceAdmission.pipelineInputValue(
                projectRoot: projectRoot,
                vmConfig: vmConfig
            )
        }.value
        return .object(object)
    }

    private func mergeCapabilityManifests(_ manifests: HostCapabilityManifest...) -> HostCapabilityManifest {
        manifests.reduce(into: [:]) { merged, manifest in
            for (capability, ops) in manifest {
                merged[capability, default: []].formUnion(ops)
            }
        }
    }

    private func callbackHostCapabilityManifest() -> HostCapabilityManifest {
        var manifest: HostCapabilityManifest = [:]

        for name in context.hostCallbacks?.registeredNames ?? [] where name.hasPrefix("host.") {
            let pieces = name.split(separator: ".")
            guard pieces.count >= 3 else { continue }
            let capability = String(pieces[1])
            let op = pieces[2...].joined(separator: ".")
            manifest[capability, default: []].insert(op)
        }

        return manifest
    }

    private func builtinHostCapabilityManifest() -> HostCapabilityManifest {
        builtinHostHandlers().mapValues { Set($0.keys) }
    }

    private func builtinHostHandlers() -> [String: [String: HostInvokeHandler]] {
        // The `codeindex` capability lived here historically; pipelines now
        // call `hostlib_code_index_*` builtins directly (the live workspace
        // state moved into harn-hostlib in v0.7.47, and the Swift CodeIndex
        // module was deleted in #403).
        [
            "workspace": workspaceHostHandlers(),
            "process": processHostHandlers(),
            "project": projectHostHandlers(),
            "session": sessionHostHandlers(),
            "permission": permissionHostHandlers(),
            "external_action": externalActionHostHandlers(),
            "protected_profile": protectedProfileHostHandlers(),
            "dashboard": dashboardHostHandlers(),
            "lsp": lspHostHandlers(),
            "agent": agentHostHandlers(),
            "interaction": interactionHostHandlers(),
            "secret": secretHostHandlers(),
            "session_inputs": sessionInputHostHandlers(),
            "credentials": credentialsHostHandlers(),
            "runtime": runtimeHostHandlers(),
            "env": envHostHandlers(),
            "merge_captain": mergeCaptainHostHandlers(),
            "prmonitor": prmonitorHostHandlers(),
            "workflow": workflowHostHandlers()
        ]
    }

    // `permission.request` bridges the harn `command_policy` consent gate
    // (`burin_command_consent`) to Burin's approval path. The real dispatch
    // lives in `HarnHostServer+CommandConsent.swift`.
    private func permissionHostHandlers() -> [String: HostInvokeHandler] {
        [
            "request": { params in await self.handleCommandPermissionRequest(params: params) }
        ]
    }

    private func dashboardHostHandlers() -> [String: HostInvokeHandler] {
        let ops = [
            "get_state",
            "patch_state",
            "create_task",
            "update_task",
            "open_canvas",
            "attach_widget",
            "schedule_job",
            "write_bulletin"
        ]
        return Dictionary(uniqueKeysWithValues: ops.map { op in
            (op, { params in
                DashboardHostService(projectRoot: self.environment.projectRoot)
                    .invoke(operation: op, params: params)
            })
        })
    }

    // `secret.*` host ops are backed by the keychain-based
    // `HarnSecretProvider`. The ops list is kept explicit here so the
    // `scripts/check-harn-host-surface.ts` drift check (which parses the
    // ops array in this file) stays in lockstep with the declared
    // manifest at
    // `Sources/BurinCore/Resources/harn-static-check-capabilities.json`.
    // The real dispatch logic lives in `HarnHostServer+Secrets.swift`
    // so `private` helpers (`resolveSecretID`, `secretProvider`, …)
    // stay file-scoped next to the provider wiring.
    private func secretHostHandlers() -> [String: HostInvokeHandler] {
        let ops = [
            "get",
            "set",
            "delete",
            "list"
        ]
        return Dictionary(uniqueKeysWithValues: ops.map { op in
            (op, { params in try await self.handleSecretInvoke(op: op, params: params) })
        })
    }

    // `credentials.*` host ops bridge to the cross-surface
    // `CredentialService` (Keychain on Apple, 0600 file on Linux/Windows).
    // Distinct from `secret.*` (which uses HarnSecretProvider's separate
    // namespace) — `credentials.*` is the same store the IDE Settings
    // pane, host provider routing, and TUI account flows all read/write,
    // so the `auth/keys.harn` pipeline stays cross-surface compatible
    // with everything that already trusts CredentialService.
    private func credentialsHostHandlers() -> [String: HostInvokeHandler] {
        let ops = [
            "get",
            "set",
            "delete",
            "list"
        ]
        return Dictionary(uniqueKeysWithValues: ops.map { op in
            (op, { params in self.handleCredentialsInvoke(op: op, params: params) })
        })
    }

    private func handleCredentialsInvoke(op: String, params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let service = CredentialService.shared
        switch op {
        case "list":
            let accounts = service.listAccounts().sorted()
            return .array(accounts.map { .string($0) })
        case "get":
            guard let account = object["account"]?.stringValue, !account.isEmpty else {
                return .object(["error": .string("credentials.get requires { account }")])
            }
            return handleCredentialsGet(
                account: account,
                environmentNames: object["environment_names"],
                service: service
            )
        case "set":
            guard let account = object["account"]?.stringValue, !account.isEmpty else {
                return .object(["error": .string("credentials.set requires { account, value }")])
            }
            guard let value = object["value"]?.stringValue else {
                return .object(["error": .string("credentials.set requires a string value")])
            }
            service.set(account, value: value)
            return .object(["account": .string(account), "stored": .bool(true)])
        case "delete":
            guard let account = object["account"]?.stringValue, !account.isEmpty else {
                return .object(["error": .string("credentials.delete requires { account }")])
            }
            service.delete(account)
            return .object(["account": .string(account), "deleted": .bool(true)])
        default:
            return .object(["error": .string("credentials: unsupported op '\(op)'")])
        }
    }

    private func workspaceHostHandlers() -> [String: HostInvokeHandler] {
        [
            "write_text": { params in self.handleFSWriteFile(params: params) },
            "compare_swap_text": { params in self.handleFSCompareSwapText(params: params) },
            "delete": { params in self.handleWorkspaceDelete(params: params) },
            "move": { params in self.handleWorkspaceMove(params: params) },
            "create_directory": { params in self.handleWorkspaceCreateDirectory(params: params) },
            "project_root": { _ in .string(self.environment.projectRoot) },
            // git and the process cwd report the root with links resolved
            // (/tmp/x is /private/tmp/x); the command policy counts both.
            "project_root_aliases": { _ in
                let root = self.environment.projectRoot
                guard let resolved = ToolchainReadRoot.canonicalPath(root), resolved != root else {
                    return .array([])
                }
                return .array([.string(resolved)])
            },
            "search": { params in self.handleWorkspaceSearch(params: params) },
            "validate_structured": { params in self.handleWorkspaceValidateStructured(params: params) },
            "append_jsonl": { params in self.handleWorkspaceAppendJSONL(params: params) },
            "invalidate_caches": { params in self.handleWorkspaceInvalidateCaches(params: params) },
            "service_status": { _ in self.handleWorkspaceServiceStatus() },
            "service_stop": { _ in await self.handleWorkspaceServiceStop() },
            "metadata_summary": { _ in self.handleWorkspaceMetadataSummary() }
        ]
    }

    // What a host still owns of `env.*`: its own OS, and running an install,
    // which is a mutation on this machine. The repo profile and the diagnosis
    // moved into the shared Harn modules some time ago, and the tool catalog
    // and the scan followed them in bc#8991, because each host answering the
    // same question with whatever it implemented is how the TUI came to serve
    // an empty catalog. Both now come from `lib/host/env-detect.harn`.
    private func envHostHandlers() -> [String: HostInvokeHandler] {
        [
            "host": { _ in .string(HostOS.current.rawValue) },
            "install": { params in await self.handleEnvInstall(params: params) }
        ]
    }

    // MARK: - workspace.service_* + workspace.metadata_summary

    private func handleWorkspaceServiceStatus() -> ACPValue {
        let controller = WorkspaceServiceController(projectRoot: environment.projectRoot)
        guard let snapshot = controller.statusSnapshot() else {
            return .object(["reachable": .bool(false)])
        }
        let uptime = Int(Date().timeIntervalSince(snapshot.state.startedAt))
        return .object([
            "reachable": .bool(snapshot.reachable),
            "pid": .int(Int(snapshot.state.pid)),
            "project_root": .string(snapshot.state.projectRoot),
            "uptime_seconds": .int(uptime),
            "languages": .array(snapshot.state.languages.map { .string($0) }),
            "socket_path": .string(snapshot.state.socketPath)
        ])
    }

    private func handleWorkspaceServiceStop() async -> ACPValue {
        let controller = WorkspaceServiceController(projectRoot: environment.projectRoot)
        switch await controller.stopIfRunning() {
        case .notRunning:
            return .object(["outcome": .string("not_running")])
        case .stoppedGracefully:
            return .object(["outcome": .string("stopped")])
        case .killed(let pid):
            return .object(["outcome": .string("killed"), "pid": .int(Int(pid))])
        }
    }

    private func handleWorkspaceMetadataSummary() -> ACPValue {
        let projectPath = environment.projectRoot
        let scanResult = environment.scanResult ?? ScanResultCache.loadLastKnown(projectRoot: projectPath)
        let store = DirectoryMetadataStore.load(from: projectPath) ?? DirectoryMetadataStore()
        let intake = ProjectIntakeStatus.capture(
            projectRoot: projectPath,
            scanResult: scanResult,
            metadataStore: store
        )
        var factsCount = 0
        var typesCount = 0
        var testCount = 0
        for (_, meta) in store.entries {
            if meta.namespace(MetadataNamespace.facts) != nil { factsCount += 1 }
            if meta.namespace(MetadataNamespace.types) != nil { typesCount += 1 }
            if meta.namespace(MetadataNamespace.test) != nil { testCount += 1 }
        }
        let gitignoreMode: String
        switch BurinGitignoreManager.configuration(projectRoot: projectPath) {
        case .projectIgnoresBurin:
            gitignoreMode = "Git already excludes .burin/"
        case .nestedBurinGitignore:
            gitignoreMode = ".burin/.gitignore splits shared context from cache/local state"
        }
        let intakeSummary = "ready=\(intake.readyForExecution ? "yes" : "no") "
            + "metadata=\(intake.metadataReadyState) "
            + "skills=\(intake.skillCount)(\(intake.skillsReady ? "ready" : intake.skillsExist ? "stale" : "missing")) "
            + "templates=\(intake.templateCount)"
        return .object([
            "entries": .int(intake.metadataEntryCount),
            "with_facts": .int(factsCount),
            "with_types": .int(typesCount),
            "with_test": .int(testCount),
            "intake_summary": .string(intakeSummary),
            "ready": .bool(intake.readyForExecution),
            "skill_count": .int(intake.skillCount),
            "skills_ready": .bool(intake.skillsReady),
            "skills_exist": .bool(intake.skillsExist),
            "template_count": .int(intake.templateCount),
            "metadata_ready_state": .string(intake.metadataReadyState),
            "gitignore_mode": .string(gitignoreMode),
            "shared_paths": .string(
                BurinArtifactCatalog.summaryDisplayPaths(for: BurinArtifactCatalog.sharedContextArtifacts)
            ),
            "cache_paths": .string(
                BurinArtifactCatalog.summaryDisplayPaths(for: BurinArtifactCatalog.machineCacheArtifacts)
            ),
            "local_paths": .string(
                BurinArtifactCatalog.summaryDisplayPaths(for: BurinArtifactCatalog.localStateArtifacts)
            )
        ])
    }

    // MARK: - env.* handlers

    private func handleEnvInstall(params: ACPValue) async -> ACPValue {
        let obj = params.objectValue ?? [:]
        let id = obj["id"]?.stringValue ?? ""
        let dryRun = obj["dry_run"]?.boolValue ?? false
        guard !id.isEmpty, let def = EnvironmentCatalog.definition(id: id) else {
            return .object(["error": .string("Unknown tool id: \(id)")])
        }
        let host = HostOS.current
        guard let command = def.installCommands.command(for: host) else {
            return .object([
                "error": .string("No install command for \(id) on \(host.rawValue)")
            ])
        }
        if dryRun {
            return .object([
                "id": .string(id),
                "display_name": .string(def.displayName),
                "host": .string(host.rawValue),
                "command": .string(command),
                "dry_run": .bool(true)
            ])
        }
        if let refusal = HostRequest.refusal { return .object(["error": .string(refusal)]) }
        let core = EnvironmentScannerCore(host: host)
        guard let result = await core.install(toolId: id) else {
            return .object([
                "error": .string("Install failed for \(id)")
            ])
        }
        return .object([
            "id": .string(id),
            "display_name": .string(def.displayName),
            "host": .string(host.rawValue),
            "command": .string(command),
            "dry_run": .bool(false),
            "result": Self.detectedToolToACP(result)
        ])
    }

    private static func detectedToolToACP(_ tool: DetectedTool) -> ACPValue {
        var statusPayload: [String: ACPValue] = [:]
        switch tool.status {
        case .found(let version, let path):
            statusPayload["kind"] = .string("found")
            statusPayload["version"] = .string(version)
            statusPayload["path"] = .string(path)
        case .notFound:
            statusPayload["kind"] = .string("not_found")
        case .neverAnswered(let reason):
            statusPayload["kind"] = .string("never_answered")
            statusPayload["reason"] = .string(reason)
        case .versionMismatch(let found, let required):
            statusPayload["kind"] = .string("version_mismatch")
            statusPayload["found"] = .string(found)
            statusPayload["required"] = .string(required)
        }
        var payload: [String: ACPValue] = [
            "id": .string(tool.id),
            "display_name": .string(tool.displayName),
            "category": .string(tool.category.rawValue),
            "status": .object(statusPayload)
        ]
        if let hint = tool.installHint {
            payload["install_hint"] = .string(hint)
        }
        if let command = tool.installCommand {
            payload["install_command"] = .string(command)
        }
        if let docs = tool.docsURL {
            payload["docs_url"] = .string(docs)
        }
        return .object(payload)
    }

    private func processHostHandlers() -> [String: HostInvokeHandler] {
        [
            "list_shells": { _ in self.handleProcessListShells() },
            "get_default_shell": { _ in self.handleProcessGetDefaultShell() },
            "set_default_shell": { params in self.handleProcessSetDefaultShell(params: params) },
            "shell_invocation": { params in self.handleProcessShellInvocation(params: params) }
        ]
    }

    private func projectHostHandlers() -> [String: HostInvokeHandler] {
        [
            "metadata_get": { params in self.handleProjectMetadataGet(params: params) },
            "metadata_inspect": { params in self.handleProjectMetadataInspect(params: params) },
            "metadata_set": { params in self.handleProjectMetadataSet(params: params) },
            "metadata_save": { _ in self.handleProjectMetadataSave() },
            "metadata_stale": { _ in self.handleProjectMetadataStale() },
            "metadata_refresh_hashes": { _ in self.handleProjectMetadataRefreshHashes() },
            "compute_content_hash": { params in
                self.handleComputeContentHash([
                    params.objectValue?["dir"] ?? .string("")
                ])
            },
            "generate_skills": { _ in await self.handleGenerateSkills() },
            "generate_templates": { _ in await self.handleGenerateTemplates() },
            "file_index": { _ in self.handleProjectFileIndex() },
            "symbol_index": { _ in self.handleProjectSymbolIndex() },
            "symbol_rank": { params in self.handleProjectSymbolRank(params: params) },
            "symbol_similarity": { params in self.handleSymbolSimilarity(params: params) },
            "intake_status": { _ in await self.handleProjectIntakeStatus() },
            "peer_presence": { params in self.handleProjectPeerPresence(params: params) },
            "peer_message": { params in self.handleProjectPeerMessage(params: params) }
        ]
    }

    private func sessionHostHandlers() -> [String: HostInvokeHandler] {
        [
            "active_roots": { _ in .array(self.environment.allProjectRoots.map { .string($0) }) },
            "load_skill": { params in try await self.handleSessionLoadSkill(params: params) },
            "preread_get": { _ in self.handleGetPrereadFiles() },
            "preread_put": { params in
                self.handleCacheFile([
                    params.objectValue?["path"] ?? .string(""),
                    params.objectValue?["value"] ?? .string("")
                ])
            },
            "preread_read_many": { params in
                self.handleParallelRead([
                    params.objectValue?["paths"] ?? .array([])
                ])
            },
            "changed_paths": { _ in self.handleSessionChangedPaths() },
            // Live, unlike the policy a turn fixed at its start: lets the
            // reviewer answer calls held on a trust the person has since given.
            "workspace_trusted": { params in
                .bool(WorkspaceTrustStore.shared.isTrusted(
                    heldRoot: params.objectValue?["root"]?.stringValue,
                    activeRoot: self.environment.projectRoot
                ))
            }
        ]
    }

    private func lspHostHandlers() -> [String: HostInvokeHandler] {
        [
            "definition": { params in await self.handleLSPRequest(method: "definition", params: params) },
            "hover": { params in await self.handleLSPRequest(method: "hover", params: params) },
            "references": { params in await self.handleLSPRequest(method: "references", params: params) },
            "diagnostics": { params in await self.handleLSPRequest(method: "diagnostics", params: params) }
        ]
    }

    private func interactionHostHandlers() -> [String: HostInvokeHandler] {
        [
            "ask": { params in
                if let answer = await self.delegate.agentDidAskQuestion(AgentQuestionRequest(arguments: params.objectValue ?? [:])) {
                    return .string(answer)
                }
                return .null
            }
        ]
    }

    private func runtimeHostHandlers() -> [String: HostInvokeHandler] {
        [
            "pipeline_input": { params in
                let payload = try await self.invokeRegisteredHostCallbackIfPresent(
                    capability: "runtime",
                    op: "pipeline_input",
                    params: params
                ) ?? self.defaultRuntimePipelineInput()
                let hosted = await self.withQuestionSurface(self.withHostOwnedUserLanguage(payload))
                let delivered = await self.withHostOwnedConnectedServices(hosted)
                self.recordPipelineInput(delivered)
                return delivered
            },
            "read_resource": { params in self.handleRuntimeReadResource(params: params) },
            "execute_hook": { params in await self.handleRuntimeExecuteHook(params: params) },
            "hook_stats": { _ in self.hookStatsACPValue() },
            "reminder_rules": { _ in
                await self.environment.userReminderRulesSnapshot().harnValue().toACPValue()
            },
            "record_run": { params in
                let workflow = params.objectValue?["workflow"]?.stringValue ?? "workflow"
                let path = params.objectValue?["path"]?.stringValue ?? ""
                let status = params.objectValue?["status"]?.stringValue ?? ""
                let fixtureType = params.objectValue?["fixture_type"]?.stringValue
                let hookMatchCount = params.objectValue?["hook_match_count"]?.intValue
                let hookFireCount = params.objectValue?["hook_fire_count"]?.intValue
                let hookBlockCount = params.objectValue?["hook_block_count"]?.intValue
                if !path.isEmpty {
                    let absolutePath = path.hasPrefix("/")
                        ? path
                        : HarnHostServer.resolvePath(path, root: self.environment.projectRoot)
                    self.pipelineBridge.recordRunRecord(
                        workflow: workflow,
                        path: path,
                        absolutePath: absolutePath,
                        status: status,
                        fixtureType: fixtureType,
                        hookMatchCount: hookMatchCount,
                        hookFireCount: hookFireCount,
                        hookBlockCount: hookBlockCount
                    )
                }
                return .bool(true)
            },
            "run_pipeline": { params in
                await self.handleRunPipeline([
                    params.objectValue?["name"] ?? .string("")
                ])
            },
            "emit_response": { params in
                let text = params.objectValue?["text"]?.stringValue ?? ""
                self.appendAssistantMessageChunk(text)
                return .null
            },
            "set_result": { params in
                if let result = try await self.invokeRegisteredHostCallbackIfPresent(
                    capability: "runtime",
                    op: "set_result",
                    params: params
                ) {
                    return result
                }
                self.cancelAttachedVMBridge()
                return .bool(true)
            },
            "set_tool_guard": { params in
                self.updateRuntimeToolGuard(params: params)
                return .bool(true)
            },
            "qc_default_model": { params in self.runtimeQCDefaultModel(params: params) }
        ]
    }

    private func runtimeQCDefaultModel(params: ACPValue) -> ACPValue {
        let provider = params.objectValue?["provider"]?.stringValue ?? ""
        guard !provider.isEmpty else { return .null }
        if let modelID = ProviderRegistry.shared.qcDefaultModel(provider: provider) {
            return .string(modelID)
        }
        return .null
    }

}
