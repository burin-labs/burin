//
//  ConversationManager+HostCallbacks.swift
//  burin
//
//  Native host callbacks and notifications for Harn agent sessions.
//

import Foundation
import os
import BurinCore

extension ConversationManager {
    func wireAgentLoopHostEvents(
        _ hostServer: HarnHostServer, vmBridge: HarnVMBridge,
        environment env: IDEAgentEnvironment, generation: UUID
    ) {
        hostServer.onWorkspaceAnchorChanged = { [weak self, weak env] change in
            Task { @MainActor in
                guard let self, self.activeVMGeneration == generation else { return }
                self.applyWorkspaceAnchorChange(change, environment: env)
            }
        }
        hostServer.onMCPCatalogChanged = { [weak env] _, _ in
            guard let projectRoot = env?.projectRoot else { return }
            Task { @MainActor in
                await MCPConnectionService.shared.refreshCatalog(projectRoot: projectRoot)
            }
        }
        hostServer.attach(to: vmBridge)
        let downstreamNotificationHandler = vmBridge.onNotification
        vmBridge.onNotification = { [weak self] method, params in
            guard let self, self.activeVMGeneration == generation else { return }
            self.handleHitlNotification(method: method, params: params)
            if method == HarnHostServer.gitHubLoginUsedMethod {
                Task { @MainActor in
                    guard self.activeVMGeneration == generation else { return }
                    self.appendConversationSystemEntry(String(localized: "GitHub access used your gh login"))
                }
            }
            downstreamNotificationHandler?(method, params)
        }
    }

    private func handleHitlNotification(method: String, params: ACPValue?) {
        guard method == "harn.hitl.requested" else { return }
        guard let summary = try? HitlPendingDecoder.decodeNotification(params) else { return }
        NotificationCenter.default.post(
            name: .hitlRequestArrived,
            object: nil,
            userInfo: [
                HitlNotificationUserInfoKey.projectRoot: projectRoot,
                HitlNotificationUserInfoKey.request: summary
            ]
        )
    }

    // MARK: - Host callbacks

    // Register IDE-specific callbacks accessible from Harn via `host_call`.
    func registerHostCallbacks(
        _ registry: HostCallbackRegistry,
        env: IDEAgentEnvironment,
        runtimeProvider: String? = nil,
        acceptedTurn: AcceptedAssistantTurn? = nil
    ) {
        let turn = acceptedTurn ?? currentAcceptedAssistantTurn ?? AcceptedAssistantTurn(
            mode: chatMode, task: entries.last(where: { $0.kind == .userMessage })?.text ?? "",
            generation: executionGeneration
        )
        // IDE-specific callbacks
        registry.register("get_chat_mode") { (_: [String: HarnValue]) -> HarnValue in
            HarnValue.string(turn.mode.rawValue.lowercased())
        }

        registry.register("host.runtime.set_result") { [weak self] args in
            guard let self else { return .bool(false) }
            self.pipelineResultText = args["text"]?.asString
            self.pipelineDidSetResult = true
            return .bool(true)
        }

        registry.register("host.runtime.pipeline_input") { [weak self] _ in
            guard let self else { return .nilValue }
            return await MainActor.run {
                let model = ModelRegistry.shared.selectedModel
                let payload = self.runtimePipelineInputPayload(
                    model: model,
                    webToolsEnabled: env.webToolsEnabled,
                    runtimeProvider: runtimeProvider,
                    acceptedTurn: turn
                )
                return payload.isEmpty ? .nilValue : .dict(payload)
            }
        }

        registerMCPConfigCallback(registry)
        registerSkillCatalogCallback(registry)
        registerSkillMatchCallback(registry)
    }

    func runtimePipelineInputPayload(
        model: LLMModel,
        webToolsEnabled: Bool? = nil,
        runtimeProvider: String? = nil,
        acceptedTurn: AcceptedAssistantTurn? = nil
    ) -> [String: HarnValue] {
        var payload: [String: HarnValue] = [:]
        let accepted = acceptedTurn ?? currentAcceptedAssistantTurn
        let mode = accepted?.mode ?? executionChatMode
        let task = accepted?.task ?? entries.last(where: { $0.kind == .userMessage })?.text
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let resumePath = currentRunRecordPath, !resumePath.isEmpty {
            payload["resume_path"] = .string(resumePath)
        }
        if let pendingSideChatFork {
            payload["fork_source_session_id"] = .string(pendingSideChatFork.sourceSessionId)
            if case .afterSourceEvent(let sourceEventId) = pendingSideChatFork.selection {
                payload["fork_source_event_id"] = .string(sourceEventId)
            }
            if let branchName = pendingSideChatFork.branchName {
                payload["fork_branch_name"] = .string(branchName)
            }
        }
        // Model normalization below reads this before final shared assembly.
        payload["selected_model"] = .string(model.id)
        payload["selected_model_id"] = .string(model.id)
        payload["selected_model_provider"] = .string(model.provider.harnName)
        payload["selected_model_context_window"] = .int(effectiveContextWindow(for: model))
        payload["selected_model_supports_vision"] = .bool(model.supportsVision)
        payload["selected_model_supports_tools"] = .bool(model.supportsTools)
        let goal = sessionGoalTurnInput()
        payload[goal.key] = .string(goal.id)
        let compactionPolicy = consumeManualCompactionPolicy()
        payload["request_model_compaction"] = .bool(
            consumeModelWindowCompactionRequest() || compactionPolicy != nil
        )
        if let compactionPolicy {
            payload["compaction_policy"] = compactionPolicy.harnValue
        }
        payload["estimated_context_tokens"] = .int(estimatedTokensUsed)
        payload["chat_mode"] = .string(mode.rawValue.lowercased())
        payload["execution"] = .dict(["cwd": .string(projectRoot)])
        let repository = WorkspaceRepositoryMetadata.observe(root: projectRoot)
        let repositoryPresence = repository.presence
        payload["workspace_repository_metadata"] = .dict([
            "root": .string(projectRoot),
            "presence": .string(repositoryPresence.rawValue),
            "starts_above": .bool(repository.startsAbove),
            "system_git_stub_unavailable": .bool(
                repositoryPresence == .present && WorkspaceRepositoryMetadata.systemGitStubUnavailable()
            )
        ])
        if let workspaceAnchor = workspaceAnchorPipelineValue() {
            payload["workspace_anchor"] = workspaceAnchor
        }
        payload["approval_policy"] = PermissionPolicyStore(
            projectRoot: projectRoot,
            workspaceTrust: replyTrust?.level ?? workspaceTrustResolver(projectRoot)
        )
            .harnApprovalPolicy(mode: ApprovalMode.current.permissionApprovalMode, asksToTrust: true)
        payload["approval_resolver"] = .string(ApprovalMode.current.approvalResolver.rawValue)
        if !loadedSkillNames.isEmpty {
            payload["loaded_skills"] = .list(loadedSkillNames.map { .string($0) })
        }
        if let personaInvocation = pendingPersonaInvocation {
            payload.merge(personaInvocation.pipelineInput) { _, new in new }
        }
        payload["turn_authority"] = .string(accepted?.authority.rawValue ?? assistantAccess.rawValue)
        payload["approved_plan"] = .bool(accepted?.approvedPlan ?? false)
        if let handoff = accepted?.planHandoff {
            payload[handoff.inputField.key] = handoff.inputField.value
        }
        Self.applyModelSelectionMetadata(to: &payload)
        if let runtimeProvider = runtimeProvider?.trimmedNonEmpty {
            // The catalog provider describes the chosen model, while the
            // runtime provider owns transport. An authenticated account with
            // no personal key executes that model through Burin managed
            // inference, so do not let catalog normalization route Harn back
            // to a direct provider that has no credential.
            payload["selected_provider"] = .string(runtimeProvider)
        }
        return AgentPipelineInput.build(
            task: task,
            model: (model.id, model.provider.harnName),
            mode: mode.rawValue.lowercased(),
            webToolsEnabled: webToolsEnabled
                ?? SettingsRegistry.bool(for: SettingsRegistry.enableWebTools, userDefaults: userDefaults),
            dryRun: false,
            fields: payload
        )
    }

    /// `host.project.mcp_config` — MCP server runtime descriptors. Every
    /// entry carries `lazy: true` so Harn only boots a server when a
    /// skill's `requires_mcp:` activates it or a tool actually
    /// dispatches into it.
    private func registerMCPConfigCallback(_ registry: HostCallbackRegistry) {
        registry.register("host.project.mcp_config") { _ in
            let projectRoot = await MainActor.run { self.projectRoot }
            let runtimeServers = MCPConnectionService.shared.runtimeServerConfigs(projectRoot: projectRoot)
            let servers = runtimeServers.map { server in
                var dict: [String: HarnValue] = [
                    "name": .string(server.name),
                    "transport": .string(server.transport.rawValue),
                    "lazy": .bool(true)
                ]
                // Do not emit `protocol_mode`: Harn removed that client option
                // in v0.10.53+. Burin still accepts `protocolMode` in mcp.json
                // for compatibility; only the resolved `protocol_version` crosses
                // this seam.
                if let protocolVersion = server.protocolVersion {
                    dict["protocol_version"] = .string(protocolVersion)
                }
                if server.eagerSchemas {
                    dict["eager_schemas"] = .bool(true)
                }
                if server.transport == .stdio {
                    dict["command"] = .string(server.command)
                    dict["args"] = .list(server.arguments.map { .string($0) })
                    dict["env"] = .dict(server.environment.mapValues { .string($0) })
                    if let workingDirectory = server.workingDirectory {
                        dict["cwd"] = .string(workingDirectory)
                    }
                } else {
                    dict["url"] = .string(server.url)
                }
                return HarnValue.dict(dict)
            }
            return .list(servers)
        }
    }

    /// `host.project.skills` — SKILL.md catalog (bundle + user + project
    /// overlays). Harn's `agent_loop({skills: ...})` matcher uses this
    /// list to pick which skills to activate per turn, which narrows the
    /// tool vocabulary via each skill's `allowed-tools:` frontmatter.
    private func registerSkillCatalogCallback(_ registry: HostCallbackRegistry) {
        registry.register("host.project.skills") { [weak self] _ in
            guard let self else { return .list([]) }
            let projectRoot = await MainActor.run { self.projectRoot }
            return .list(self.automaticSkillCatalogEntries(for: projectRoot))
        }
    }

    /// ACP `skill/match` — promotes skills explicitly loaded from the
    /// command palette so the next turn re-activates them immediately.
    /// Named outside `host.<cap>.<op>` so it is not advertised as a
    /// host-call capability (bc#6543).
    private func registerSkillMatchCallback(_ registry: HostCallbackRegistry) {
        registry.register(HarnHostServer.skillMatchCallbackName) { [weak self] args in
            guard let self else {
                return .dict(["matches": .list([])])
            }

            let loadedSkillNames = await MainActor.run { self.loadedSkillNames }
            guard !loadedSkillNames.isEmpty else {
                return .dict(["matches": .list([])])
            }

            let candidateObjects = args["candidates"]?.asList ?? []
            let candidateNames: Set<String> = Set(candidateObjects.compactMap { candidate in
                candidate.asDict?["name"]?.asString
            })

            let matches = loadedSkillNames.enumerated().compactMap { index, name -> HarnValue? in
                guard candidateNames.contains(name) else { return nil }
                return .dict([
                    "name": .string(name),
                    "score": .float(Double(loadedSkillNames.count - index)),
                    "reason": .string("Loaded via command palette")
                ])
            }

            return .dict(["matches": .list(matches)])
        }
    }
}
