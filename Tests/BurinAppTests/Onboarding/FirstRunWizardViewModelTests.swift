import Foundation
import Combine
import XCTest
@testable import BurinApp
@testable import BurinCore
import AcceptanceSupport

@MainActor
final class FirstRunWizardViewModelTests: XCTestCase {
    private var tempDir: URL!
    private var defaultsSuiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-first-run-view-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defaultsSuiteName = "burin.first-run-view-model.\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        if let defaultsSuiteName {
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuiteName)
        }
        tempDir = nil
        defaultsSuiteName = nil
        try await super.tearDown()
    }

    func testProviderAndPrivacyStepsLeadToOfflineDemoWithoutDetectedProvider() {
        let viewModel = makeViewModel()

        XCTAssertTrue(viewModel.canContinueFromProviderStep)

        viewModel.continueFromProviderStep()

        XCTAssertEqual(viewModel.state.step, .privacyChoices)
        viewModel.privacyStore.setAllowTrainingDiscounts(true)
        XCTAssertFalse(viewModel.privacyStore.isSaved)
        viewModel.continueFromPrivacyStep()
        XCTAssertEqual(viewModel.state.step, .privacyChoices)
        XCTAssertNotNil(viewModel.errorMessage)
        viewModel.privacyStore.setInferenceReach(.localOnly)
        XCTAssertTrue(viewModel.privacyStore.isSaved)
        viewModel.continueFromPrivacyStep()
        XCTAssertEqual(viewModel.state.step, .demoCTA)
        XCTAssertNil(viewModel.errorMessage)
    }

    func testManualKeyAdvancesOnlyAfterTheBackendRetainsIt() async {
        for acceptsWrites in [false, true] {
            let backend = WizardCredentialBacking(acceptsWrites: acceptsWrites)
            let client = BurinCredentialClient(backend: backend)
            let viewModel = makeViewModel(
                credentialClient: client,
                initialState: FirstRunWizardState(step: .providerDetection, remoteProviderConsent: true)
            )
            viewModel.manualProvider = .anthropic
            viewModel.manualAPIKey = "fixture-provider-key"
            XCTAssertTrue(viewModel.canContinueFromProviderStep)
            let settled = expectation(description: "the verified credential write settles")
            let observation = viewModel.$state.combineLatest(viewModel.$errorMessage).sink { state, error in
                if acceptsWrites ? state.step == .privacyChoices : error != nil {
                    settled.fulfill()
                }
            }

            viewModel.continueFromProviderStep()
            await fulfillment(of: [settled], timeout: 3)
            observation.cancel()

            XCTAssertEqual(backend.setAttempts, 1, "the real backend write must be reached")
            let persisted = FirstRunWizardStore(configDirectory: tempDir).loadState()
            if acceptsWrites {
                XCTAssertEqual(viewModel.state.step, .privacyChoices)
                XCTAssertEqual(persisted.step, .privacyChoices)
                XCTAssertEqual(backend.get(LLMProviderType.anthropic.credentialAccount), "fixture-provider-key")
                XCTAssertNil(viewModel.errorMessage)
            } else {
                XCTAssertEqual(viewModel.state.step, .providerDetection)
                XCTAssertEqual(persisted.step, .providerDetection)
                XCTAssertEqual(viewModel.errorMessage, SettingsL10n.APIKeys.keySaveFailed)
                XCTAssertEqual(viewModel.manualAPIKey, "fixture-provider-key", "keep the input available for retry")
                XCTAssertNil(backend.get(LLMProviderType.anthropic.credentialAccount))
            }
        }
    }

    func testASavedKeyIsReplacedOnlyWhenThePersonAgrees() async throws {
        let account = LLMProviderType.anthropic.credentialAccount
        let backend = WizardCredentialBacking(acceptsWrites: true)
        backend.set(account, value: "fixture-old-key")
        let viewModel = makeViewModel(
            credentialClient: BurinCredentialClient(backend: backend),
            initialState: FirstRunWizardState(step: .providerDetection, remoteProviderConsent: true)
        )
        viewModel.manualProvider = .anthropic
        viewModel.manualAPIKey = "fixture-new-key"

        func pressContinue() async throws -> SavedKeyGuard.Question {
            let asked = expectation(description: "the person is asked")
            let observation = viewModel.keyGuard.$question.compactMap { $0 }.first().sink { _ in asked.fulfill() }
            viewModel.continueFromProviderStep()
            await fulfillment(of: [asked], timeout: 3)
            observation.cancel()
            await Task.yield()
            return try XCTUnwrap(viewModel.keyGuard.question)
        }

        let first = try await pressContinue()
        XCTAssertEqual(first.title, SettingsL10n.APIKeys.replaceSavedKeyQuestion("Anthropic"))
        XCTAssertEqual(backend.get(account), "fixture-old-key", "The key was replaced before the answer.")
        viewModel.keyGuard.question = nil
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(backend.get(account), "fixture-old-key", "Cancelling must keep the saved key.")
        XCTAssertEqual(viewModel.state.step, .providerDetection)
        XCTAssertEqual(viewModel.manualAPIKey, "fixture-new-key")

        await (try pressContinue()).replace()
        XCTAssertEqual(backend.get(account), "fixture-new-key")
        XCTAssertEqual(viewModel.state.step, .privacyChoices)
    }

    func testTheKeysCommandLeavesASavedKeyInPlace() async {
        let backend = WizardCredentialBacking(acceptsWrites: true)
        backend.set("openai", value: "fixture-old-key")
        let credentials = BurinCredentialClient(backend: backend)
        let manager = ConversationManager()

        _ = await manager.renderKeysCommand("/keys set openai fixture-new-key", credentials: credentials)
        XCTAssertEqual(backend.get("openai"), "fixture-old-key")
        _ = await manager.renderKeysCommand("/keys set anthropic fixture-new-key", credentials: credentials)
        XCTAssertEqual(backend.get("anthropic"), "fixture-new-key")
    }

    func testAKeyFromTheEnvironmentIsNotASavedKey() async {
        let account = LLMProviderType.openai.credentialAccount
        let credentials = BurinCredentialClient(backend: WizardCredentialBacking(acceptsWrites: true))
        setenv("BURIN_FIXTURE_KEY", "fixture-environment-key", 1)
        defer { unsetenv("BURIN_FIXTURE_KEY") }
        let inUse = await credentials.effectiveValue(envKey: "BURIN_FIXTURE_KEY", account: account)
        XCTAssertEqual(inUse, "fixture-environment-key")
        let loss = await SavedKeyGuard.loss(of: account, whenSaving: "fixture-new-key", in: credentials)
        XCTAssertEqual(loss, .none)
    }

    func testAKeyStoreThatDoesNotAnswerIsNotTreatedAsEmpty() async {
        let keyGuard = SavedKeyGuard(credentials: UnansweredCredentialClient())
        var stored = false
        await keyGuard.save("fixture-new-key", account: "openai", name: "OpenAI") { stored = true }
        XCTAssertFalse(stored)
        XCTAssertEqual(keyGuard.question?.title, SettingsL10n.APIKeys.replaceUnreadKeyQuestion("OpenAI"))
    }

    func testDemoStepExplainsTheModelThatWillRun() {
        let viewModel = makeViewModel()

        XCTAssertTrue(viewModel.willUseOfflineDemo)
        XCTAssertFalse(viewModel.demoModelName.isEmpty)
    }

    func testLeavingOnboardingCancelsAPendingAdmissionLaunch() async throws {
        try await assertPendingLaunchCancellation(skipping: true)
    }

    func testDismissingOnboardingCancelsAPendingAdmissionLaunch() async throws {
        try await assertPendingLaunchCancellation(skipping: false)
    }

    private func waitForAdmissionStart(_ signal: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: signal.wait(timeout: .now() + 5) == .success)
            }
        }
    }

    private func assertPendingLaunchCancellation(skipping: Bool) async throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let client = HarnInferenceAdmissionClient(binaryResolver: { "/harn" }, runner: { _, _, _, _, _ in
            started.signal()
            guard release.wait(timeout: .now() + 5) == .success else {
                throw HarnInferenceAdmissionClient.AdmissionError.unavailable
            }
            return SubprocessDrainResult(exitCode: 1, stdout: "", stderr: "")
        })
        let viewModel = makeViewModel(admissionClient: client)
        viewModel.privacyStore.setInferenceReach(.localOnly)
        let launch = Task { try await viewModel.openDemo() }
        let previewStarted = await waitForAdmissionStart(started)
        defer { release.signal() }
        XCTAssertTrue(previewStarted, "The launch must reach the actual admission boundary")
        if skipping {
            viewModel.skipWizard()
        } else {
            viewModel.cancelPendingDemoLaunch()
        }
        release.signal()
        do {
            _ = try await launch.value
            XCTFail("Leaving onboarding must prevent the pending demo launch")
        } catch is CancellationError { }
        XCTAssertFalse(viewModel.state.demoAccepted)
    }

    func testAnOlderAdmissionCannotOverrideANewerFailedPreview() async throws {
        let firstStarted = DispatchSemaphore(value: 0)
        let secondStarted = DispatchSemaphore(value: 0)
        let firstRelease = DispatchSemaphore(value: 0)
        let secondRelease = DispatchSemaphore(value: 0)
        let calls = MutexBox<Int>(initialState: 0)
        let client = HarnInferenceAdmissionClient(binaryResolver: { "/harn" }, runner: { _, arguments, _, _, _ in
            let invocation = calls.withLock { count in count += 1; return count }
            let started = invocation == 1 ? firstStarted : secondStarted
            let release = invocation == 1 ? firstRelease : secondRelease
            started.signal()
            guard release.wait(timeout: .now() + 5) == .success else {
                throw HarnInferenceAdmissionClient.AdmissionError.unavailable
            }
            if invocation == 2 { return SubprocessDrainResult(exitCode: 1, stdout: "", stderr: "") }
            let request = try JSONDecoder().decode(HarnInferenceAdmissionRequest.self, from: Data(arguments[3].utf8))
            // Wire JSON, not the generated memberwise initializer, so a field Harn adds
            // to the snapshot cannot break this test's compilation.
            let boundary = try request.boundary.map {
                let encoded = try JSONEncoder().encode($0)
                let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
                return #","effective_boundary":\#(json)"#
            } ?? ""
            let output = #"{"schema":"harn.llm.inference-admission/v1","provider":"\#(request.provider)","model":"\#(request.model)","status":"admitted","training_control_planned":false,"data_posture":"default"\#(boundary)}"#
            return SubprocessDrainResult(exitCode: 0, stdout: output, stderr: "")
        })
        defer { firstRelease.signal(); secondRelease.signal() }
        let viewModel = makeViewModel(admissionClient: client)
        viewModel.privacyStore.setInferenceReach(.localOnly)
        let first = Task { await viewModel.refreshAdmission() }
        let firstReached = await waitForAdmissionStart(firstStarted)
        XCTAssertTrue(firstReached)
        let second = Task { await viewModel.refreshAdmission() }
        let secondReached = await waitForAdmissionStart(secondStarted)
        XCTAssertTrue(secondReached)
        firstRelease.signal()
        let oldAdmitted = await first.value
        XCTAssertFalse(oldAdmitted, "An older successful reply cannot supersede the pending newer decision")
        secondRelease.signal()
        let newAdmitted = await second.value
        XCTAssertFalse(newAdmitted)
        XCTAssertTrue(viewModel.willUseOfflineDemo)
    }

    func testRequestedDemoRequiresASavedPrivacyChoice() throws {
        XCTAssertEqual(makeViewModel(demoRequested: true).state.step, .privacyChoices)
        let privacy = PrivacyProfileStore(configPath: tempDir.appendingPathComponent("config.json").path)
        privacy.setInferenceReach(.anyHosted)
        XCTAssertTrue(privacy.isSaved)
        XCTAssertEqual(makeViewModel(demoRequested: true).state.step, .demoCTA)
    }

    private func makeViewModel(
        credentialClient: (any BurinCredentialProviding)? = nil,
        initialState: FirstRunWizardState? = nil,
        admissionClient: HarnInferenceAdmissionClient = HarnInferenceAdmissionClient(),
        demoRequested: Bool = false
    ) -> FirstRunWizardViewModel {
        let defaults = TestUserDefaults.suite(defaultsSuiteName)!
        let store = FirstRunWizardStore(configDirectory: tempDir)
        if let initialState {
            do { try store.saveState(initialState) } catch { XCTFail("Could not seed wizard state: \(error)") }
        }
        let credentials = credentialClient ?? EmptyCredentialClient()
        return FirstRunWizardViewModel(
            store: store,
            detector: FirstRunProviderDetector(environment: [:], httpClient: UnavailableFirstRunHTTPClient()),
            secrets: SecretsManager(envCandidates: [], credentialClient: credentials),
            modelRegistry: ModelRegistry(defaults: defaults),
            credentialClient: credentials,
            privacy: PrivacyProfileStore(configPath: tempDir.appendingPathComponent("config.json").path),
            admissionClient: admissionClient,
            demoRequested: demoRequested
        )
    }
}

private final class WizardCredentialBacking: BurinCredentialBacking, @unchecked Sendable {
    private struct State: Sendable {
        var values: [String: String] = [:]
        var setAttempts = 0
    }
    private let state = MutexBox(initialState: State())
    private let acceptsWrites: Bool

    init(acceptsWrites: Bool) { self.acceptsWrites = acceptsWrites }

    var setAttempts: Int { state.withLock { $0.setAttempts } }
    func listAccounts() -> [String] { state.withLock { $0.values.keys.sorted() } }
    func get(_ account: String) -> String? { state.withLock { $0.values[account] } }
    func set(_ account: String, value: String) {
        state.withLock {
            $0.setAttempts += 1
            if acceptsWrites { $0.values[account] = value }
        }
    }
    func delete(_ account: String) { _ = state.withLock { $0.values.removeValue(forKey: account) } }
}

@MainActor
private final class UnansweredCredentialClient: BurinCredentialProviding {
    func listAccounts() async -> [String] { [] }
    func get(_ account: String) async -> String? { nil }
    func set(_ account: String, value: String) async {}
    func setAndVerify(_ account: String, value: String) async -> Bool { false }
    func delete(_ account: String) async {}
    func didLastReadTimeOut(for account: String) -> Bool { true }
}

private struct UnavailableFirstRunHTTPClient: FirstRunHTTPClient {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw URLError(.cannotConnectToHost)
    }
}
