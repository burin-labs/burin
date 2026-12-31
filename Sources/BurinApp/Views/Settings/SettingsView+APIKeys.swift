//
//  SettingsView+APIKeys.swift
//  burin
//
//  Settings sections: API key management and user rules.
//

import SwiftUI
import BurinCore

extension SettingsView {

    // MARK: - API Keys

    var apiKeysSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if secrets.credentialStoreReadUnavailable {
                HStack(alignment: .top, spacing: 8) {
                    Label(SettingsL10n.APIKeys.savedKeysUnavailable, systemImage: "exclamationmark.triangle")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.warning)
                    Spacer()
                    Button(SettingsL10n.APIKeys.retrySavedKeys) {
                        retryCredentialLookup()
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                }
                .accessibilityElement(children: .combine)
            }

            HStack {
                Text(SettingsRow.apiKeys.title)
                    .font(.system(.headline))
                    .foregroundColor(BurinColors.accent)
                Spacer()
                                Button(action: { runAllHealthchecks() }, label: {
                    HStack(spacing: 4) {
                        if healthcheckRunning {
                            ProgressView()
                                .scaleEffect(0.5)
                                .frame(width: 12, height: 12)
                        }
                        Text(SettingsL10n.APIKeys.verifyAll)
                            .font(.burin(BurinFontSize.label))
                    }
                })
                .disabled(healthcheckRunning)
                .buttonStyle(.plain)
                .plainButtonHover()
                .foregroundColor(BurinColors.accent)
            }
            .settingsSearchAnchor(SettingsRow.apiKeys)

            // Anthropic
            apiKeyField(config: APIKeyFieldConfig(
                label: SettingsL10n.APIKeys.anthropicAPIKey,
                placeholder: "sk-ant-...",
                input: $anthropicKeyInput,
                showKey: $showAnthropicKey,
                badge: APIKeyStatusBadge.badge(for: .anthropic, in: credentialReadiness),
                healthStatus: healthStatuses["Anthropic"],
                provider: .anthropic,
                onSave: {
                    Task { @MainActor in
                        if let apiKey = await saveProviderCredential(.anthropic, value: anthropicKeyInput) {
                            validateKey(provider: "Anthropic") {
                                await ProviderHealthcheck.checkAnthropic(apiKey: apiKey)
                            }
                        }
                    }
                }
            ))

            Divider()

            // OpenAI
            apiKeyField(config: APIKeyFieldConfig(
                label: SettingsL10n.APIKeys.openAIAPIKey,
                placeholder: "sk-...",
                input: $openAIKeyInput,
                showKey: $showOpenAIKey,
                badge: APIKeyStatusBadge.badge(for: .openai, in: credentialReadiness),
                healthStatus: healthStatuses["OpenAI"],
                provider: .openai,
                onSave: {
                    Task { @MainActor in
                        if let apiKey = await saveProviderCredential(.openai, value: openAIKeyInput) {
                            validateKey(provider: "OpenAI") {
                                await ProviderHealthcheck.checkOpenAI(apiKey: apiKey)
                            }
                        }
                    }
                }
            ))

            Divider()

            // OpenRouter
            apiKeyField(config: APIKeyFieldConfig(
                label: SettingsL10n.APIKeys.openRouterAPIKey,
                placeholder: "sk-or-v1-...",
                input: $openRouterKeyInput,
                showKey: $showOpenRouterKey,
                badge: APIKeyStatusBadge.badge(for: .openrouter, in: credentialReadiness),
                healthStatus: healthStatuses["OpenRouter"],
                provider: .openrouter,
                onSave: {
                    Task { @MainActor in
                        if let apiKey = await saveProviderCredential(.openrouter, value: openRouterKeyInput) {
                            validateKey(provider: "OpenRouter") {
                                await ProviderHealthcheck.checkOpenRouter(apiKey: apiKey)
                            }
                        }
                    }
                }
            ))

            Divider()

            // Vercel AI Gateway
            apiKeyField(config: APIKeyFieldConfig(
                label: SettingsL10n.APIKeys.vercelAIGatewayAPIKey,
                placeholder: String(localized: "AI Gateway key"),
                input: $vercelAIGatewayKeyInput,
                showKey: $showVercelAIGatewayKey,
                badge: APIKeyStatusBadge.badge(for: .vercelAIGateway, in: credentialReadiness),
                healthStatus: healthStatuses["Vercel AI Gateway"],
                provider: .vercelAIGateway,
                onSave: {
                    Task { @MainActor in
                        if let apiKey = await saveProviderCredential(
                            .vercelAIGateway,
                            value: vercelAIGatewayKeyInput
                        ) {
                            validateKey(provider: "Vercel AI Gateway") {
                                await ProviderHealthcheck.checkVercelAIGateway(apiKey: apiKey)
                            }
                        }
                    }
                }
            ))

            Divider()

            // Hugging Face
            apiKeyField(config: APIKeyFieldConfig(
                label: SettingsL10n.APIKeys.huggingFaceAPIKey,
                placeholder: "hf_...",
                input: $huggingFaceKeyInput,
                showKey: $showHuggingFaceKey,
                badge: APIKeyStatusBadge.badge(for: .huggingface, in: credentialReadiness),
                healthStatus: healthStatuses["Hugging Face"],
                provider: .huggingface,
                onSave: {
                    Task { @MainActor in
                        if let apiKey = await saveProviderCredential(.huggingface, value: huggingFaceKeyInput) {
                            validateKey(provider: "Hugging Face") {
                                await ProviderHealthcheck.checkHuggingFace(apiKey: apiKey)
                            }
                        }
                    }
                }
            ))

            Divider()

            // Together AI
            apiKeyField(config: APIKeyFieldConfig(
                label: String(localized: "Together AI API Key"),
                placeholder: "tgp_v1_...",
                input: $togetherAIKeyInput,
                showKey: $showTogetherAIKey,
                badge: APIKeyStatusBadge.badge(for: .together, in: credentialReadiness),
                healthStatus: healthStatuses["Together AI"],
                provider: .together,
                onSave: {
                    Task { @MainActor in
                        if let apiKey = await saveProviderCredential(.together, value: togetherAIKeyInput) {
                            validateKey(provider: "Together AI") {
                                await ProviderHealthcheck.checkTogetherAI(apiKey: apiKey)
                            }
                        }
                    }
                }
            ))

            Divider()

            // GitHub
            apiKeyField(config: APIKeyFieldConfig(
                label: SettingsL10n.APIKeys.githubPAT,
                placeholder: "ghp_...",
                input: $githubTokenInput,
                showKey: $showGitHubToken,
                badge: secrets.hasGitHubToken ? .ready(SettingsL10n.APIKeys.keySaved) : APIKeyStatusBadge.none,
                healthStatus: nil,
                onSave: {
                    Task { @MainActor in
                        let trimmed = githubTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        await BurinCredentialClient.shared.set("github", value: trimmed)
                        secrets.githubToken = trimmed
                        GitHubService.shared.configure(token: trimmed)
                    }
                }
            ))

            Divider()

            localLLMSection

            VStack(alignment: .leading, spacing: 4) {
                Text(SettingsL10n.APIKeys.apiKeysHelp)
                Text(SettingsL10n.APIKeys.keysAreSharedNote)
            }
            .font(.burin(BurinFontSize.label))
            .foregroundColor(BurinColors.textMuted)
        }
        .settingsSectionCard()
    }

    private struct APIKeyFieldConfig {
        let label: String
        let placeholder: String
        let input: Binding<String>
        let showKey: Binding<Bool>
        let badge: APIKeyStatusBadge
        let healthStatus: HealthcheckResult?
        var provider: LLMProviderType?
        let onSave: () -> Void
    }

    private func apiKeyField(config: APIKeyFieldConfig) -> some View {
        let label = config.label
        let placeholder = config.placeholder
        let input = config.input
        let showKey = config.showKey
        let badge = config.badge
        let healthStatus = config.healthStatus
        let onSave = config.onSave
        return VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))

            let canReveal = APIKeyRevealState.canReveal(input: input.wrappedValue)
            let revealed = APIKeyRevealState.isRevealed(
                toggle: showKey.wrappedValue,
                input: input.wrappedValue
            )

            HStack(spacing: 8) {
                if revealed {
                    TextField(placeholder, text: input)
                        .textFieldStyle(.burin)
                        .font(.burin(BurinFontSize.body))
                } else {
                    SecureField(placeholder, text: input)
                        .textFieldStyle(.burin)
                        .font(.burin(BurinFontSize.body))
                }

                Button(action: { showKey.wrappedValue.toggle() }, label: {
                    Image(systemName: APIKeyRevealState.iconName(
                        toggle: showKey.wrappedValue,
                        input: input.wrappedValue
                    ))
                    .font(.burin(BurinFontSize.bodyLarge))
                })
                .buttonStyle(PlainButtonStyle())
                .plainButtonHover()
                .disabled(!canReveal)
                .opacity(canReveal ? 1 : 0.35)
                .accessibilityLabel(APIKeyRevealState.accessibilityLabel(
                    toggle: showKey.wrappedValue,
                    input: input.wrappedValue
                ))
                .accessibilityHint(APIKeyRevealState.accessibilityHint(input: input.wrappedValue))

                Button(L10n.Common.save, action: onSave)
                    .disabled(input.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let notice = providerNotice, notice.provider == config.provider {
                Text(notice.message).font(.burin(BurinFontSize.label))
            }

            if let status = healthStatus {
                HStack(spacing: 4) {
                    Image(systemName: status.valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(status.valid ? BurinColors.success : BurinColors.danger)
                        .font(.burin(BurinFontSize.label))
                    Text(status.message)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(status.valid ? BurinColors.success : BurinColors.danger)
                }
            } else if case .ready(let text) = badge {
                statusLine(text, ok: true)
            } else if case .problem(let text) = badge {
                statusLine(text, ok: false)
            }
        }
    }

    private func statusLine(_ text: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(ok ? BurinColors.success : BurinColors.danger)
                .font(.burin(BurinFontSize.label))
            Text(text)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(ok ? BurinColors.success : BurinColors.danger)
        }
    }

    /// Re-read the credential ladder. Called when the pane appears and after a
    /// save, because both change what a turn would resolve.
    func refreshCredentialReadiness() {
        credentialReadiness = HarnLLMEnvironment.credentialReadiness()
    }

    private func validateKey(provider: String, check: @escaping () async -> HealthcheckResult) {
        Task {
            let result = await check()
            await MainActor.run {
                healthStatuses[provider] = result
            }
        }
    }

    private func saveProviderCredential(_ provider: LLMProviderType, value: String) async -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        await BurinCredentialClient.shared.set(provider.credentialAccount, value: trimmed)
        switch provider {
        case .anthropic:
            secrets.anthropicAPIKey = trimmed
        case .openai:
            secrets.openAIAPIKey = trimmed
        case .openrouter:
            secrets.openRouterAPIKey = trimmed
        case .vercelAIGateway:
            secrets.vercelAIGatewayAPIKey = trimmed
        case .huggingface:
            secrets.huggingFaceAPIKey = trimmed
        case .together:
            secrets.togetherAIAPIKey = trimmed
        case .dashscope:
            secrets.dashScopeAPIKey = trimmed
        case .fireworks:
            secrets.fireworksAPIKey = trimmed
        case .moonshot:
            secrets.moonshotAPIKey = trimmed
        case .deepinfra:
            secrets.deepInfraAPIKey = trimmed
        case .sambanova:
            secrets.sambaNovaAPIKey = trimmed
        case .local, .ollama, .llamacpp, .mlx:
            break
        case .baseten, .bedrock, .cerebras, .cohere, .deepseek, .gemini, .groq,
             .inception, .minimax, .mistral, .nvidia, .vertex, .xai, .zai:
            break
        }
        refreshCredentialReadiness()
        providerNotice = privacyStore.noteConfiguredProviders(projectRoot: conversation.projectRoot)
            .map { (provider, $0) }
        return trimmed
    }

    private func retryCredentialLookup() {
        Task { @MainActor in
            await secrets.reloadFromCredentialBridge()
            anthropicKeyInput = secrets.anthropicAPIKey
            openAIKeyInput = secrets.openAIAPIKey
            openRouterKeyInput = secrets.openRouterAPIKey
            vercelAIGatewayKeyInput = secrets.vercelAIGatewayAPIKey
            huggingFaceKeyInput = secrets.huggingFaceAPIKey
            togetherAIKeyInput = secrets.togetherAIAPIKey
            githubTokenInput = secrets.githubToken
            refreshCredentialReadiness()
        }
    }

    private var localLLMSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(SettingsRow.localModelServer.title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))

            HStack(spacing: 8) {
                Text(SettingsL10n.APIKeys.localLLMBaseURL)
                    .font(.burin(BurinFontSize.label))
                    .frame(width: 90, alignment: .leading)

                TextField("http://127.0.0.1:8000", text: $localLLMBaseURLInput)
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.body))
            }

            HStack(spacing: 8) {
                Text(SettingsL10n.APIKeys.localLLMModelID)
                    .font(.burin(BurinFontSize.label))
                    .frame(width: 90, alignment: .leading)

                TextField("qwen2.5-coder-32b", text: $localLLMModelInput)
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.body))

                Button(L10n.Common.save) {
                    saveLocalLLMConfiguration()
                }
                .disabled(localLLMBaseURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || localLLMModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button(SettingsL10n.APIKeys.localLLMDiscover) {
                    discoverLocalLLMModels()
                }
                .disabled(localLLMBaseURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !localLLMDiscoveredModels.isEmpty {
                HStack(spacing: 8) {
                    Text(SettingsL10n.APIKeys.detected)
                        .font(.burin(BurinFontSize.label))
                        .frame(width: 90, alignment: .leading)

                    Picker(SettingsL10n.APIKeys.detected, selection: $localLLMModelInput) {
                        ForEach(localLLMDiscoveredModels, id: \.id) { model in
                            Text(model.name).tag(model.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .settingsPicker()
                }
            }

            if let status = healthStatuses["Local"] {
                HStack(spacing: 4) {
                    Image(systemName: status.valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(status.valid ? BurinColors.success : BurinColors.danger)
                        .font(.burin(BurinFontSize.label))
                    Text(status.message)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(status.valid ? BurinColors.success : BurinColors.danger)
                }
            } else if LocalLLMSettings.isConfigured() {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(BurinColors.success)
                        .font(.burin(BurinFontSize.label))
                    Text(SettingsL10n.APIKeys.configured)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.success)
                }
            }

            Text(SettingsRow.localModelServer.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)
        }
        .settingsSearchAnchor(SettingsRow.localModelServer)
    }

    private func saveLocalLLMConfiguration() {
        let baseURL = localLLMBaseURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelID = localLLMModelInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseURL.isEmpty, !modelID.isEmpty else { return }
        LocalLLMSettings.saveConfiguration(baseURL: baseURL, modelID: modelID)
        if modelRegistry.openWeightBackend == .local || modelRegistry.selectedModel.provider == .local {
            if let model = modelRegistry.modelsForProvider(.local).first(where: { $0.id == modelID }) {
                modelRegistry.selectModel(model)
            }
        }
        healthStatuses["Local"] = HealthcheckResult(
            provider: "Local",
            valid: true,
            message: "Saved \(modelID)"
        )
    }

    private func discoverLocalLLMModels() {
        let baseURL = localLLMBaseURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseURL.isEmpty else { return }
        Task {
            do {
                let models = try await LocalLLMSettings.fetchModels(baseURL: baseURL)
                await MainActor.run {
                    localLLMDiscoveredModels = models
                    LocalLLMSettings.saveDiscoveredModels(models)
                    if localLLMModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let first = models.first {
                        localLLMModelInput = first.id
                    }
                    healthStatuses["Local"] = HealthcheckResult(
                        provider: "Local",
                        valid: true,
                        message: "Connected (\(models.count) model\(models.count == 1 ? "" : "s"))"
                    )
                }
            } catch {
                await MainActor.run {
                    healthStatuses["Local"] = HealthcheckResult(
                        provider: "Local",
                        valid: false,
                        message: "Connection error: \(error.localizedDescription)"
                    )
                }
            }
        }
    }

    private func runAllHealthchecks() {
        healthcheckRunning = true
        healthStatuses.removeAll()
        Task {
            async let or = secrets.hasOpenRouterKey
                ? ProviderHealthcheck.checkOpenRouter(apiKey: secrets.openRouterAPIKey) : nil
            async let vercel = secrets.hasVercelAIGatewayKey
                ? ProviderHealthcheck.checkVercelAIGateway(apiKey: secrets.vercelAIGatewayAPIKey) : nil
            async let anth = secrets.hasAnthropicKey
                ? ProviderHealthcheck.checkAnthropic(apiKey: secrets.anthropicAPIKey) : nil
            async let oai = secrets.hasOpenAIKey
                ? ProviderHealthcheck.checkOpenAI(apiKey: secrets.openAIAPIKey) : nil
            async let hf = secrets.hasHuggingFaceKey
                ? ProviderHealthcheck.checkHuggingFace(apiKey: secrets.huggingFaceAPIKey) : nil
            async let tog = secrets.hasTogetherAIKey
                ? ProviderHealthcheck.checkTogetherAI(apiKey: secrets.togetherAIAPIKey) : nil
            async let local: HealthcheckResult? = {
                guard let baseURL = LocalLLMSettings.configuredBaseURL() else { return nil }
                do {
                    let models = try await LocalLLMSettings.fetchModels(baseURL: baseURL)
                    return HealthcheckResult(
                        provider: "Local",
                        valid: true,
                        message: "Connected (\(models.count) model\(models.count == 1 ? "" : "s"))"
                    )
                } catch {
                    return HealthcheckResult(
                        provider: "Local",
                        valid: false,
                        message: "Connection error: \(error.localizedDescription)"
                    )
                }
            }()

            let results = [await or, await vercel, await anth, await oai, await hf, await tog, await local]
                .compactMap { $0 }
            await MainActor.run {
                for result in results {
                    healthStatuses[result.provider] = result
                }
                healthcheckRunning = false
            }
        }
    }

    // MARK: - User Rules

    var userRulesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(SettingsRow.userRules.title)
                    .font(.system(.headline))
                    .foregroundColor(BurinColors.accent)
                Spacer()
                if !rulesText.isEmpty {
                    Text(SettingsL10n.APIKeys.ruleCount(rulesText.split(separator: "\n").count))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                }
            }

            Text(SettingsRow.userRules.help)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(BurinColors.textMuted)

            TextEditor(text: $rulesText)
                .font(.burin(BurinFontSize.body))
                .frame(minHeight: 80, maxHeight: 160)
                .background(BurinColors.surfaceSubtle)
                .overlay(
                    RoundedRectangle(cornerRadius: BurinCornerRadius.md)
                        .stroke(BurinColors.accent.opacity(0.15), lineWidth: 1)
                )
                .continuousCornerRadius(BurinCornerRadius.md)
                .onChange(of: rulesText) { _, newValue in
                    conversation.userRules = newValue
                }

            Text(SettingsL10n.APIKeys.userRulesExample)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted.opacity(0.6))
                .italic()
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.userRules)
    }
}
