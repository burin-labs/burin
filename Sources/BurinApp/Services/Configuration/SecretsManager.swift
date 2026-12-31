//
//  SecretsManager.swift
//  burin
//
//  Loads API keys from the process environment, Burin user config, and Keychain.
//

import Foundation
import os.log
import BurinCore

@MainActor
class SecretsManager: ObservableObject {
    private static let logger = Logger(subsystem: "com.burin.code", category: "SecretsManager")
    static let shared = SecretsManager()

    @Published var anthropicAPIKey: String = ""
    @Published var openAIAPIKey: String = ""
    @Published var openRouterAPIKey: String = ""
    @Published var vercelAIGatewayAPIKey: String = ""
    @Published var huggingFaceAPIKey: String = ""
    @Published var togetherAIAPIKey: String = ""
    @Published var dashScopeAPIKey: String = ""
    @Published var fireworksAPIKey: String = ""
    @Published var moonshotAPIKey: String = ""
    @Published var deepInfraAPIKey: String = ""
    @Published var sambaNovaAPIKey: String = ""
    @Published var githubToken: String = ""
    @Published private(set) var credentialStoreReadUnavailable = false

    private var envPath: String?
    private let candidateOverrides: [String]?
    private var hasCandidateOverrides: Bool { candidateOverrides != nil }
    /// Read each time: a folder's file counts from the moment it is trusted.
    private var envCandidates: [String] { candidateOverrides ?? Self.defaultEnvCandidates() }
    private let credentialClient: BurinCredentialProviding

    init(
        envCandidates: [String]? = nil,
        credentialClient: BurinCredentialProviding? = nil
    ) {
        candidateOverrides = envCandidates
        self.credentialClient = credentialClient ?? BurinCredentialClient.shared
        loadFromEnv()
    }

    /// Refresh every published key in priority order: environment variable,
    /// .env file, bridge-managed credential. First non-empty source wins per
    /// provider. Called at init and on .env change.
    func loadFromEnv() {
        credentialStoreReadUnavailable = false
        resetLoadedKeys()

        let dotenv = readDotEnvFile()?.values ?? [:]
        loadFromProcessAndDotEnv(dotenv)
        Task { @MainActor in
            await loadFromBridgeCredentials(fallback: dotenv)
        }
    }

    func reloadFromCredentialBridge() async {
        credentialStoreReadUnavailable = false
        let dotenv = readDotEnvFile()?.values ?? [:]
        loadFromProcessAndDotEnv(dotenv)
        await loadFromBridgeCredentials(fallback: dotenv)
    }

    private func loadFromProcessAndDotEnv(_ dotenv: [String: String]) {
        anthropicAPIKey = processOrDotEnvValue(envKey: "ANTHROPIC_API_KEY", fallback: dotenv) ?? ""
        openAIAPIKey = processOrDotEnvValue(envKey: "OPENAI_API_KEY", fallback: dotenv) ?? ""
        openRouterAPIKey = processOrDotEnvValue(envKey: "OPENROUTER_API_KEY", fallback: dotenv) ?? ""
        vercelAIGatewayAPIKey = processOrDotEnvValue(envKey: "AI_GATEWAY_API_KEY", fallback: dotenv)
            ?? processOrDotEnvValue(envKey: "VERCEL_AI_GATEWAY_API_KEY", fallback: dotenv) ?? ""
        huggingFaceAPIKey = processOrDotEnvValue(envKey: "HUGGINGFACE_API_KEY", fallback: dotenv)
            ?? processOrDotEnvValue(envKey: "HF_TOKEN", fallback: dotenv) ?? ""
        togetherAIAPIKey = processOrDotEnvValue(envKey: "TOGETHER_AI_API_KEY", fallback: dotenv) ?? ""
        dashScopeAPIKey = processOrDotEnvValue(envKey: "DASHSCOPE_API_KEY", fallback: dotenv)
            ?? processOrDotEnvValue(envKey: "ALIBABA_API_KEY", fallback: dotenv) ?? ""
        fireworksAPIKey = processOrDotEnvValue(envKey: "FIREWORKS_API_KEY", fallback: dotenv) ?? ""
        moonshotAPIKey = processOrDotEnvValue(envKey: "MOONSHOT_API_KEY", fallback: dotenv)
            ?? processOrDotEnvValue(envKey: "MOONSHOT_AI_API_KEY", fallback: dotenv)
            ?? processOrDotEnvValue(envKey: "KIMI_API_KEY", fallback: dotenv) ?? ""
        deepInfraAPIKey = processOrDotEnvValue(envKey: "DEEPINFRA_API_KEY", fallback: dotenv)
            ?? processOrDotEnvValue(envKey: "DEEPINFRA_TOKEN", fallback: dotenv) ?? ""
        sambaNovaAPIKey = processOrDotEnvValue(envKey: "SAMBANOVA_API_KEY", fallback: dotenv) ?? ""
        githubToken = processOrDotEnvValue(envKey: "GITHUB_TOKEN", fallback: dotenv) ?? ""
    }

    private func loadFromBridgeCredentials(fallback dotenv: [String: String]) async {
        anthropicAPIKey = await bridgeValue(envKeys: ["ANTHROPIC_API_KEY"], account: "anthropic", fallback: dotenv)
        openAIAPIKey = await bridgeValue(envKeys: ["OPENAI_API_KEY"], account: "openai", fallback: dotenv)
        openRouterAPIKey = await bridgeValue(envKeys: ["OPENROUTER_API_KEY"], account: "openrouter", fallback: dotenv)
        vercelAIGatewayAPIKey = await bridgeValue(
            envKeys: ["AI_GATEWAY_API_KEY", "VERCEL_AI_GATEWAY_API_KEY"],
            account: "vercel_ai_gateway",
            fallback: dotenv
        )
        huggingFaceAPIKey = await bridgeValue(
            envKeys: ["HUGGINGFACE_API_KEY", "HF_TOKEN"],
            account: "huggingface",
            fallback: dotenv
        )
        togetherAIAPIKey = await bridgeValue(envKeys: ["TOGETHER_AI_API_KEY"], account: "together", fallback: dotenv)
        dashScopeAPIKey = await bridgeValue(
            envKeys: ["DASHSCOPE_API_KEY", "ALIBABA_API_KEY"],
            account: "dashscope",
            fallback: dotenv
        )
        fireworksAPIKey = await bridgeValue(envKeys: ["FIREWORKS_API_KEY"], account: "fireworks", fallback: dotenv)
        moonshotAPIKey = await bridgeValue(
            envKeys: ["MOONSHOT_API_KEY", "KIMI_API_KEY"],
            account: "moonshot",
            fallback: dotenv
        )
        deepInfraAPIKey = await bridgeValue(
            envKeys: ["DEEPINFRA_API_KEY", "DEEPINFRA_TOKEN"],
            account: "deepinfra",
            fallback: dotenv
        )
        sambaNovaAPIKey = await bridgeValue(envKeys: ["SAMBANOVA_API_KEY"], account: "sambanova", fallback: dotenv)
        githubToken = await bridgeValue(envKeys: ["GITHUB_TOKEN"], account: "github", fallback: dotenv)
    }

    /// First non-nil bridge credential across the provider's env-key
    /// spellings (primary first), or "" when none resolves.
    private func bridgeValue(
        envKeys: [String],
        account: String,
        fallback dotenv: [String: String]
    ) async -> String {
        if let value = CredentialPrecedence.resolve(
            envKeys: envKeys,
            processEnvironment: ProcessInfo.processInfo.environment,
            dotenv: dotenv
        )?.value {
            return value
        }

        let value = await credentialClient.get(account)
        if credentialClient.didLastReadTimeOut(for: account) {
            credentialStoreReadUnavailable = true
        }
        return value ?? ""
    }

    private func processOrDotEnvValue(envKey: String, fallback: [String: String]) -> String? {
        CredentialPrecedence.resolve(
            envKeys: [envKey],
            processEnvironment: ProcessInfo.processInfo.environment,
            dotenv: fallback
        )?.value
    }

    /// The current project/user `.env` contents as a dict, read fresh from the
    /// same candidate paths `loadFromEnv` uses. The agent environment builder
    /// uses it to resolve only the catalog providers declared for a Harn
    /// session. Process env still wins at the call site, matching
    /// `processOrDotEnvValue`.
    func loadedDotEnv(projectRoot: String? = nil) -> [String: String] {
        loadedDotEnvFile(projectRoot: projectRoot)?.values ?? [:]
    }

    /// The same read, keeping which file answered, so a caller can say where a
    /// key came from instead of guessing which rung of the file tier it was.
    func loadedDotEnvFile(projectRoot: String? = nil) -> CredentialPrecedence.LoadedDotEnv? {
        if let projectRoot, !hasCandidateOverrides {
            return CredentialPrecedence.loadFirstDotEnv(candidates: Self.defaultEnvCandidates(environment: ProcessInfo.processInfo.environment, projectRoot: projectRoot))
        }
        return readDotEnvFile()
    }

    private func readDotEnvFile() -> CredentialPrecedence.LoadedDotEnv? {
        if let loaded = CredentialPrecedence.loadFirstDotEnv(candidates: envCandidates) {
            envPath = loaded.path
            return loaded
        }
        Self.logger.info("No .env file found. Checked: \(self.envCandidates.map { ($0 as NSString).standardizingPath })")
        return nil
    }

    static func decodeDotEnvEscapes(_ input: String) -> String {
        CredentialPrecedence.decodeDotEnvEscapes(input)
    }

    private func resetLoadedKeys() {
        anthropicAPIKey = ""
        openAIAPIKey = ""
        openRouterAPIKey = ""
        vercelAIGatewayAPIKey = ""
        huggingFaceAPIKey = ""
        togetherAIAPIKey = ""
        dashScopeAPIKey = ""
        fireworksAPIKey = ""
        moonshotAPIKey = ""
        deepInfraAPIKey = ""
        sambaNovaAPIKey = ""
        githubToken = ""
        envPath = nil
    }

    /// Environment variables that name the canonical `.env` pointer shared with
    /// the eval tooling (`scripts/harnw`, `scripts/run-eval.sh`,
    /// `scripts/provider-key-preflight.mjs`). When set, the pointed-at file is
    /// the single source of truth for provider credentials, so the IDE reads the
    /// same rich `.env` those surfaces do and the thin `~/.burin/.env` fallback
    /// can no longer shadow it. `BURIN_EVAL_ENV_FILE` is primary;
    /// `BURIN_EVAL_DOTENV_PATH` is the long-standing alias.
    static let canonicalEnvFileKeys = CredentialPrecedence.canonicalEnvFileKeys

    private static func defaultEnvCandidates() -> [String] {
        defaultEnvCandidates(environment: ProcessInfo.processInfo.environment)
    }

    static func defaultEnvCandidates(environment: [String: String], projectRoot: String? = nil) -> [String] {
        // The IDE-only extra is the `.build/debug` relative `.env`. Pointer
        // vs user-fallback ranking lives in BurinCore so headless hosts
        // execute the same search. A folder that is not trusted could name its
        // own key or server and receive the person's prompts, so its file is out.
        CredentialPrecedence.defaultDotEnvCandidates(
            environment: environment,
            projectRoots: CredentialPrecedence.projectRoots(explicit: projectRoot, environment: environment)
                .filter(WorkspaceTrustStore.shared.allowsProjectPrograms(in:)),
            extraCandidates: [Bundle.main.bundlePath + "/../../.env"]
        )
    }

    var hasAnthropicKey: Bool { !anthropicAPIKey.isEmpty }
    var hasOpenAIKey: Bool { !openAIAPIKey.isEmpty }
    var hasOpenRouterKey: Bool { !openRouterAPIKey.isEmpty }
    var hasVercelAIGatewayKey: Bool { !vercelAIGatewayAPIKey.isEmpty }
    var hasHuggingFaceKey: Bool { !huggingFaceAPIKey.isEmpty }
    var hasTogetherAIKey: Bool { !togetherAIAPIKey.isEmpty }
    var hasDashScopeKey: Bool { !dashScopeAPIKey.isEmpty }
    var hasFireworksKey: Bool { !fireworksAPIKey.isEmpty }
    var hasMoonshotKey: Bool { !moonshotAPIKey.isEmpty }
    var hasDeepInfraKey: Bool { !deepInfraAPIKey.isEmpty }
    var hasSambaNovaKey: Bool { !sambaNovaAPIKey.isEmpty }
    var hasGitHubToken: Bool { !githubToken.isEmpty }
}
