//
//  FirstRunWizardView.swift
//  BurinApp
//
//  First-run provider setup and demo launch flow.
//

import SwiftUI
import BurinCore
import os

/// Onboarding failures are reported to the reader in product words; the
/// subsystem's own output lands here instead.
private let firstRunLog = Logger(subsystem: "com.burin.code", category: "FirstRun")

@MainActor
final class FirstRunWizardViewModel: ObservableObject {
    @Published var state: FirstRunWizardState
    @Published var detections: [FirstRunProviderDetection] = []
    @Published var isDetecting = false
    @Published var manualProvider: LLMProviderType = .anthropic
    @Published var manualAPIKey = ""
    @Published var errorMessage: String?
    @Published var fileBlurbGenerationEnabled = false
    @Published private(set) var isOpeningDemo = false
    @Published private var admittedContext: AdmissionContext?

    struct AdmissionContext: Equatable {
        let privacy: PrivacyProfile
        let isSaved: Bool
        let provider: String
        let model: String
        let environment: [String: String]
    }

    private let admissionClient: HarnInferenceAdmissionClient
    private var demoLaunchGeneration = 0
    private var admissionGeneration = 0

    var admissionContext: AdmissionContext {
        let resolution = HarnLLMEnvironment.admissionContext(
            privacy: privacy.profile, providerName: modelRegistry.selectedModel.provider.harnName,
            modelName: modelRegistry.selectedModel.id
        )
        return AdmissionContext(
            privacy: privacy.profile, isSaved: privacy.isSaved,
            provider: resolution.route.runtimeProvider, model: resolution.route.modelID,
            environment: resolution.environment
        )
    }

    private let store: FirstRunWizardStore
    private let detector: FirstRunProviderDetector
    private let secrets: SecretsManager
    private let modelRegistry: ModelRegistry
    private let credentialClient: BurinCredentialProviding
    let keyGuard: SavedKeyGuard
    private let privacy: PrivacyProfileStore

    var privacyStore: PrivacyProfileStore { privacy }

    init(
        store: FirstRunWizardStore = .standard,
        detector: FirstRunProviderDetector = FirstRunProviderDetector(),
        secrets: SecretsManager? = nil,
        modelRegistry: ModelRegistry? = nil,
        credentialClient: BurinCredentialProviding? = nil,
        privacy: PrivacyProfileStore? = nil,
        admissionClient: HarnInferenceAdmissionClient = HarnInferenceAdmissionClient(),
        demoRequested: Bool = false
    ) {
        self.store = store
        self.detector = detector
        self.secrets = secrets ?? .shared
        self.modelRegistry = modelRegistry ?? .shared
        let credentials = credentialClient ?? BurinCredentialClient.shared
        self.credentialClient = credentials
        self.keyGuard = SavedKeyGuard(credentials: credentials)
        self.admissionClient = admissionClient
        let privacyStore = privacy ?? .shared
        self.privacy = privacyStore
        var loaded = store.loadState()
        if demoRequested {
            loaded.step = privacyStore.isSaved ? .demoCTA : .privacyChoices
        }
        if loaded.step == .demoCTA && !privacyStore.isSaved {
            loaded.step = .privacyChoices
        }
        self.state = loaded
        self.fileBlurbGenerationEnabled = FileBlurbSettings.load().enabled
    }

    var selectedDetection: FirstRunProviderDetection? {
        guard let id = state.selectedProviderID else { return nil }
        return detections.first { $0.id == id }
    }

    var canContinueFromProviderStep: Bool {
        let trimmedKey = manualAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            return state.remoteProviderConsent
        }
        if let selectedDetection {
            return !selectedDetection.requiresRemoteConsent || state.remoteProviderConsent
        }
        return true
    }

    var willUseOfflineDemo: Bool {
        !privacy.isSaved || admittedContext != admissionContext || !hasLiveProviderConfigured
    }

    @discardableResult
    func refreshAdmission() async -> Bool {
        admissionGeneration += 1
        let generation = admissionGeneration
        let context = admissionContext
        admittedContext = nil
        guard context.isSaved else { return false }
        guard let snapshot = try? await admissionClient.preview(
            provider: context.provider, model: context.model, privacy: context.privacy,
            environment: context.environment, directory: FileManager.default.homeDirectoryForCurrentUser.path
        ), snapshot.status == .admitted, admissionContext == context,
        generation == admissionGeneration else { return false }
        admittedContext = context
        return true
    }

    var demoModelName: String {
        demoModel.name
    }

    func scanProviders() async {
        isDetecting = true
        detections = await detector.detect()
        for detection in detections where detection.source == .ollama {
            modelRegistry.reconcileLocalModelInventory(
                provider: .ollama,
                installed: detection.installedModelIDs
            )
        }
        if state.selectedProviderID == nil {
            state.selectedProviderID = detections.first?.id
            persistState()
        }
        isDetecting = false
    }

    func selectDetection(_ detection: FirstRunProviderDetection) {
        state.selectedProviderID = detection.id
        if !detection.requiresRemoteConsent {
            state.remoteProviderConsent = false
        }
        persistState()
    }

    func setRemoteProviderConsent(_ value: Bool) {
        state.remoteProviderConsent = value
        persistState()
    }

    func setFileBlurbGenerationEnabled(_ value: Bool) {
        do {
            fileBlurbGenerationEnabled = try FileBlurbSettings.update { $0.enabled = value }.enabled
            NotificationCenter.default.post(name: .fileBlurbSettingsChanged, object: nil)
        } catch {
            fileBlurbGenerationEnabled = FileBlurbSettings.load().enabled
            errorMessage = String(localized: "Could not save file caption settings. Check that your Burin settings file is writable.")
        }
    }

    func continueFromProviderStep() {
        errorMessage = nil
        if !manualAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let provider = manualProvider
            let key = manualAPIKey
            Task { @MainActor in
                await keyGuard.save(key, account: provider.credentialAccount, name: provider.rawValue) {
                    guard await self.saveManualAPIKey(key, for: provider) else { return }
                    self.state.step = .privacyChoices
                    self.persistState()
                }
            }
            return
        }
        if let detection = selectedDetection {
            Task { @MainActor in
                guard await applyDetection(detection) else { return }
                state.step = .privacyChoices
                persistState()
            }
            return
        }
        state.step = .privacyChoices
        persistState()
    }

    func continueFromPrivacyStep() {
        guard privacy.isSaved else {
            errorMessage = SettingsL10n.Privacy.choiceRequired
            return
        }
        errorMessage = nil
        state.step = .demoCTA
        persistState()
    }

    func skipWizard() {
        cancelPendingDemoLaunch()
        finish(demoAccepted: false)
    }

    func cancelPendingDemoLaunch() {
        demoLaunchGeneration += 1
        admissionGeneration += 1
        admittedContext = nil
    }

    func openDemo() async throws -> FirstRunDemoLaunchRequest {
        isOpeningDemo = true
        defer { isOpeningDemo = false }
        let generation = demoLaunchGeneration
        let admitted = await refreshAdmission()
        try Task.checkCancellation()
        guard generation == demoLaunchGeneration else { throw CancellationError() }
        let useOfflineMock = !admitted || willUseOfflineDemo
        if useOfflineMock {
            selectOfflineMockModel()
        }
        let projectURL = try FirstRunDemoProject.prepare()
        let request = FirstRunDemoProject.launchRequest(
            projectURL: projectURL,
            useOfflineMock: useOfflineMock
        )
        finish(demoAccepted: true)
        return request
    }

    func finish(demoAccepted: Bool) {
        state.demoAccepted = demoAccepted
        do {
            try store.markCompleted(state)
            UserDefaults.standard.set(true, forKey: "burin_hasCompletedOnboarding")
        } catch {
            errorMessage = FirstRunProblem.message(for: error) { diagnostic in
                firstRunLog.error("first run: \(diagnostic, privacy: .public)")
            }
        }
    }

    private var hasLiveProviderConfigured: Bool {
        let route = HarnLLMEnvironment.route(
            providerName: modelRegistry.selectedModel.provider.harnName,
            modelName: modelRegistry.selectedModel.id
        )
        switch route.supply {
        case .direct:
            return true
        case .local:
            // A catalog-local automatic default describes the desired route,
            // not proof that its runtime is installed and reachable.
            return modelRegistry.selectedProvider == .local
                ? LocalLLMSettings.isConfigured()
                : selectedDetection?.provider == modelRegistry.selectedProvider
        case .fixture, .unavailable:
            return false
        }
    }

    private var demoModel: LLMModel {
        if willUseOfflineDemo,
           let offlineModel = modelRegistry.modelsForProvider(.ollama).first {
            return offlineModel
        }
        return modelRegistry.selectedModel
    }

    private func applyDetection(_ detection: FirstRunProviderDetection) async -> Bool {
        switch detection.provider {
        case .local:
            if let baseURL = detection.baseURL,
               let modelID = detection.modelID {
                LocalLLMSettings.saveConfiguration(baseURL: baseURL, modelID: modelID)
                LocalLLMSettings.saveDiscoveredModels([
                    LocalLLMSettings.RemoteModel(id: modelID, name: modelID)
                ])
            }
            selectFirstModel(for: .local)
        case .ollama:
            guard let installed = detection.installedModelIDs,
                  await modelRegistry.selectInstalledModel(provider: .ollama, installed: installed) else {
                errorMessage = SettingsL10n.Models.installedModelUnavailable
                return false
            }
        default:
            selectFirstModel(for: detection.provider)
        }
        secrets.loadFromEnv()
        return true
    }

    private func saveManualAPIKey(_ key: String, for provider: LLMProviderType) async -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard await credentialClient.setAndVerify(provider.credentialAccount, value: trimmed) else {
            errorMessage = SettingsL10n.APIKeys.keySaveFailed
            return false
        }
        await secrets.reloadFromCredentialBridge()
        selectFirstModel(for: provider)
        return true
    }

    private func selectFirstModel(for provider: LLMProviderType) {
        modelRegistry.selectProvider(provider)
    }

    private func selectOfflineMockModel() {
        if modelRegistry.selectedProvider == .ollama {
            return
        }
        selectFirstModel(for: .ollama)
    }

    private func persistState() {
        do {
            try store.saveState(state)
        } catch {
            errorMessage = FirstRunProblem.message(for: error) { diagnostic in
                firstRunLog.error("first run: \(diagnostic, privacy: .public)")
            }
        }
    }
}

struct FirstRunWizardView: View {
    @StateObject private var viewModel: FirstRunWizardViewModel
    let openDemo: (FirstRunDemoLaunchRequest) -> Void
    let onFinished: () -> Void

    init(
        demoRequested: Bool = false,
        openDemo: @escaping (FirstRunDemoLaunchRequest) -> Void,
        onFinished: @escaping () -> Void
    ) {
        self.init(
            viewModel: FirstRunWizardViewModel(demoRequested: demoRequested),
            openDemo: openDemo,
            onFinished: onFinished
        )
    }

    init(
        viewModel: @autoclosure @escaping () -> FirstRunWizardViewModel,
        openDemo: @escaping (FirstRunDemoLaunchRequest) -> Void,
        onFinished: @escaping () -> Void
    ) {
        self._viewModel = StateObject(wrappedValue: viewModel())
        self.openDemo = openDemo
        self.onFinished = onFinished
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(BurinSpacing.xl)

            Divider()

            // Detected providers and the consent row can outgrow the fixed sheet; the body
            // scrolls so the footer stays pinned instead of being pushed past the bottom edge.
            ScrollView {
                Group {
                    switch viewModel.state.step {
                    case .providerDetection:
                        providerStep
                    case .privacyChoices:
                        privacyStep
                    case .demoCTA:
                        demoStep
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(BurinSpacing.xl)
            }
            .frame(maxHeight: .infinity)

            if let error = viewModel.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(BurinColors.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, BurinSpacing.xl)
                    .padding(.bottom, BurinSpacing.md)
            }

            footer
        }
        .frame(width: 720, height: 560)
        .background(BurinColors.appBackground)
        .task {
            if viewModel.state.step == .providerDetection {
                await viewModel.scanProviders()
            }
            await viewModel.refreshAdmission()
        }
        .onChange(of: viewModel.admissionContext) { _, _ in
            Task { await viewModel.refreshAdmission() }
        }
        .asksBeforeReplacingSavedKey(viewModel.keyGuard)
        .onDisappear { viewModel.cancelPendingDemoLaunch() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.lg) {
            VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                Text(headerTitle)
                    .font(.burin(BurinFontSize.title, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(headerSubtitle)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }

            Spacer()
            Text("Step \(stepNumber) of \(FirstRunWizardStep.allCases.count)")
                .font(.burin(BurinFontSize.label))
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    private var headerTitle: String {
        switch viewModel.state.step {
        case .providerDetection: "Welcome to Burin"
        case .privacyChoices: "Choose your privacy settings"
        case .demoCTA: "Try a sample project"
        }
    }

    private var headerSubtitle: String {
        switch viewModel.state.step {
        case .providerDetection:
            "Connect a model: a local model server or your own API key."
        case .privacyChoices:
            "Control where your code can go."
        case .demoCTA:
            "Try a small change in a sample folder and see what happened."
        }
    }

    private var stepNumber: Int {
        switch viewModel.state.step {
        case .providerDetection: 1
        case .privacyChoices: 2
        case .demoCTA: 3
        }
    }

    private var providerStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("You can also continue without a model to try a recorded sample.")
                .font(.burin(BurinFontSize.label))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Detected providers")
                        .font(.burin(BurinFontSize.headline, weight: .semibold))
                    Spacer()
                    if viewModel.isDetecting {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Scanning providers")
                    } else {
                        Button(action: {
                            Task { await viewModel.scanProviders() }
                        }, label: {
                            Label("Rescan", systemImage: "arrow.clockwise")
                        })
                        .buttonStyle(.borderless)
                        .help("Scan local model servers and environment keys again")
                    }
                }

                if viewModel.detections.isEmpty && !viewModel.isDetecting {
                    Label("No local model server or environment key was found.", systemImage: "magnifyingglass")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(viewModel.detections) { detection in
                            providerDetectionRow(detection)
                        }
                    }
                }

                Divider()

                manualKeySection
            }
        }
    }

    private func providerDetectionRow(_ detection: FirstRunProviderDetection) -> some View {
        let selected = viewModel.state.selectedProviderID == detection.id
        return Button(action: { viewModel.selectDetection(detection) }, label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : detection.provider.iconName)
                    .font(.burin(BurinFontSize.title, weight: .semibold))
                    .foregroundColor(selected ? BurinColors.accent : .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(detection.title)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                    Text(detection.detail)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Text(detection.isLocal ? "Local" : "Remote")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(detection.isLocal ? BurinColors.success : BurinColors.warning)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? BurinColors.accentWash : BurinColors.surfaceSubtle)
            .continuousCornerRadius(BurinCornerRadius.md)
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .accessibilityLabel("\(detection.title), \(detection.isLocal ? "local" : "remote")")
        .accessibilityHint(detection.detail)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var manualKeySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add an API key (optional)")
                .font(.burin(BurinFontSize.headline, weight: .semibold))

            Text("Provider")
                .font(.burin(BurinFontSize.subheadline, weight: .medium))

            Picker("Provider", selection: $viewModel.manualProvider) {
                Text("Anthropic").tag(LLMProviderType.anthropic)
                Text("OpenAI").tag(LLMProviderType.openai)
                Text("OpenRouter").tag(LLMProviderType.openrouter)
                Text("Vercel AI Gateway").tag(LLMProviderType.vercelAIGateway)
            }
            .pickerStyle(.segmented)
            .settingsPicker()
            .accessibilityLabel("API key provider")

            HStack(spacing: 8) {
                SecureField(viewModel.manualProvider.apiKeyPlaceholder, text: $viewModel.manualAPIKey)
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.body))
                    .accessibilityLabel("\(viewModel.manualProvider.rawValue) API key")

                Link("Get key", destination: viewModel.manualProvider.signupURL)
                    .font(.burin(BurinFontSize.label, weight: .medium))
            }

            if selectedRemoteProviderRequiresConsent || !viewModel.manualAPIKey.isEmpty {
                Toggle(isOn: Binding(
                    get: { viewModel.state.remoteProviderConsent },
                    set: { viewModel.setRemoteProviderConsent($0) }
                )) {
                    Text("I understand remote model calls can send demo code to \(remoteConsentProviderName).")
                        .font(.burin(BurinFontSize.body))
                }
                .toggleStyle(.burinCheckbox)
                .accessibilityHint("Required before using a remote provider")
            }
        }
    }

    private var selectedRemoteProviderRequiresConsent: Bool {
        viewModel.selectedDetection?.requiresRemoteConsent == true
    }

    private var remoteConsentProviderName: String {
        if !viewModel.manualAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return viewModel.manualProvider.rawValue
        }
        return viewModel.selectedDetection?.provider.rawValue ?? viewModel.manualProvider.rawValue
    }

    private var privacyStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            PrivacyInferenceChoicesView(store: viewModel.privacyStore, onboarding: true)

            DisclosureGroup("Optional settings") {

                Toggle(isOn: Binding(
                    get: { viewModel.fileBlurbGenerationEnabled },
                    set: { viewModel.setFileBlurbGenerationEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Describe files with a model")
                            .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                        Text("Fill gaps in repository descriptions. Off by default; model calls are capped at $0.25 per project each day. When you open a trusted project, file names, paths, and short excerpts go to the chosen model.")
                            .font(.burin(BurinFontSize.label))
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.burinSwitch)
                .accessibilityHint("Repository text is used first. Model-generated captions are optional.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var demoStep: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xl) {
            Text("Burin opens a copy of a small sample project. Your own files stay untouched.")
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                if viewModel.willUseOfflineDemo {
                    Text("Recorded responses are available for this sample.")
                } else {
                    Text("Burin will make a live AI request using your privacy choices.")
                    Text("If it cannot connect, it will tell you what to do next.")
                        .font(.burin(BurinFontSize.label))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                Text("Requested change")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Text(FirstRunDemoProject.suggestedPrompt)
            }
        }
        .font(.burin(BurinFontSize.body))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        BurinSheetFooter(horizontalPadding: BurinSpacing.xl) {
            Button("Skip") {
                viewModel.skipWizard()
                onFinished()
            }
            .buttonStyle(.burinStandard)
            .keyboardShortcut(.cancelAction)
            .accessibilityHint("Finish setup without opening the demo project")
        } trailing: {
            if viewModel.state.step == .providerDetection {
                Button(action: {
                    viewModel.continueFromProviderStep()
                }, label: {
                    Label("Continue", systemImage: "arrow.right")
                })
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(!viewModel.canContinueFromProviderStep)
                .help("Continue to privacy choices")
            } else if viewModel.state.step == .privacyChoices {
                Button(action: { viewModel.continueFromPrivacyStep() }, label: {
                    Label("Continue", systemImage: "arrow.right")
                })
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
                .help("Continue to the demo step")
            } else {
                Button(action: {
                    Task { @MainActor in
                        do {
                            let request = try await viewModel.openDemo()
                            openDemo(request)
                            onFinished()
                        } catch is CancellationError {
                            // Leaving onboarding cancels its pending launch.
                        } catch {
                            viewModel.errorMessage = FirstRunProblem.message(for: error) { diagnostic in
                                firstRunLog.error("first run: \(diagnostic, privacy: .public)")
                            }
                        }
                    }
                }, label: {
                    Label("Open sample project", systemImage: "play.fill")
                })
                .buttonStyle(.burinPrimary)
                .disabled(viewModel.isOpeningDemo)
                .keyboardShortcut(.defaultAction)
                .help("Open the bundled demo project and start the agent prompt")
            }
        }
    }
}

private extension LLMProviderType {
    var apiKeyPlaceholder: String {
        switch self {
        case .anthropic:
            return "sk-ant-..."
        case .openai:
            return "sk-..."
        case .openrouter:
            return "sk-or-v1-..."
        case .vercelAIGateway:
            return "AI Gateway key"
        default:
            return "API key"
        }
    }

    var signupURL: URL {
        switch self {
        case .anthropic:
            return URL(string: "https://console.anthropic.com/settings/keys")!
        case .openai:
            return URL(string: "https://platform.openai.com/api-keys")!
        case .openrouter:
            return URL(string: "https://openrouter.ai/settings/keys")!
        case .vercelAIGateway:
            return URL(string: "https://vercel.com/ai-gateway")!
        default:
            return URL(string: "https://github.com/burin-labs/burin#set-up-a-model-bring-your-own-key")!
        }
    }
}
