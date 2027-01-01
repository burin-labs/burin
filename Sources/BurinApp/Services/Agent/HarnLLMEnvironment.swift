//
//  HarnLLMEnvironment.swift
//  BurinApp
//
//  Builds the explicit launch environment needed by Harn LLM sessions.
//  Harn snapshots these values through ACP session grants; they are not an
//  ambient session environment.
//

import Foundation
import BurinCore

enum HarnLLMEnvironment {

    /// The semantic source of model responses for one agent turn.
    ///
    /// Live-provider work and fixture-backed Harn work share the runtime and
    /// host path, but only the former consumes provider supply.
    enum ModelSource: Sendable, Equatable {
        case liveProvider
        case fixture

        var requiresLiveProvider: Bool { self == .liveProvider }
    }

    enum Supply: String, Sendable, Equatable {
        case fixture = "Fixture"
        case local = "Local"
        case direct = "Direct"
        case unavailable = "Unavailable"

        /// How a person reads where the model's answers come from. `rawValue`
        /// stays the diagnostic vocabulary.
        var displayLabel: String {
            switch self {
            case .fixture: String(localized: "Test run")
            case .local: String(localized: "On this Mac")
            case .direct: String(localized: "Your API key")
            case .unavailable: String(localized: "Not connected")
            }
        }

        /// The compact form beside a model name in the panel header,
        /// e.g. "Claude Haiku 5.5 (API)" or "Gemma 4 26B MoE (on this Mac)".
        var shortLabel: String {
            switch self {
            case .fixture: String(localized: "Test")
            case .local: String(localized: "on this Mac")
            case .direct: String(localized: "API")
            case .unavailable: String(localized: "Not connected")
            }
        }
    }

    struct Route: Sendable, Equatable {
        let modelID: String
        let catalogProvider: String
        let runtimeProvider: String
        let supply: Supply
        let explanation: String
        /// The other computer a local model server runs on; nil on this Mac.
        var serverHost: String?

        var displayLabel: String {
            serverHost == nil ? supply.displayLabel : String(localized: "On another computer")
        }

        var shortLabel: String {
            serverHost == nil ? supply.shortLabel : String(localized: "on another computer")
        }
    }

    struct Resolution {
        let environment: [String: String]
        let route: Route
    }

    /// Which rung of the credential precedence ladder answered for a provider.
    /// The file rung carries the file that answered: the pointer, a project
    /// root's `.env` and the user fallback are all that rung, so only the
    /// path says which one it was.
    enum CredentialSupply: Sendable, Equatable {
        case processEnvironment
        case environmentFile(path: String)
        case saved
    }

    /// Whether a provider's credential can actually serve a turn.
    ///
    /// Product chrome and turn execution have to agree about which providers
    /// are configured, and they can only agree by asking the same question.
    /// "A value is stored" is a different question: it misses the two sources
    /// that outrank storage, and it cannot see that projection will drop the
    /// value before any turn receives it (bc#6651, bc#6656).
    enum CredentialReadiness: Sendable, Equatable {
        /// No rung of the ladder answered. A turn on this provider has nothing
        /// to dispatch with.
        case absent
        /// A credential resolved and will reach the runtime.
        case usable(CredentialSupply)
        /// A credential resolved, but system credential access is turned off
        /// for this process, so projection deliberately grants nothing and the
        /// value is dropped before a turn sees it. Values that are already
        /// opaque references are exempt: projection forwards those untouched.
        case blockedByDisabledCredentialAccess(CredentialSupply)
    }

    /// What the credential precedence ladder found for one provider: the
    /// environment name to declare it under, the value, and which rung
    /// answered.
    struct ResolvedCredential: Sendable, Equatable {
        let envKey: String
        let value: String
        let supply: CredentialSupply
    }

    typealias ProviderCredentialResolver = (
        ProviderRegistry.Provider,
        SecretsManager,
        CredentialPrecedence.LoadedDotEnv?
    ) -> ResolvedCredential?

    /// Every main-actor fact a resolution needs, read before any credential is
    /// projected. Gathering and assembly stay on the main actor; only the
    /// projection in between leaves it, because only the projection blocks.
    private struct Inputs {
        let selectedProvider: String
        let selectedModel: String
        let providerCredentials: [String: String]
        let sdkEnvironment: [String: String]
        let selectedCredentialEnvKey: String?
        let selectedProviderNeedsNoKey: Bool
        let catalogProvider: ProviderRegistry.Provider?
    }

    /// How long one request to another computer may take, unless a caller needs more.
    static let defaultRequestLimitSeconds = 135

    /// Build the smallest provider environment for a Harn LLM session.
    ///
    /// One-shot consumers receive only their selected provider. The full agent
    /// opts into `includeEscalationCandidates` because its Harn-owned
    /// cheap-to-frontier ladder can switch to any currently usable catalog
    /// provider. Harn's ACP environment policy then admits exactly these
    /// declared opaque references; Harn resolves their durable secret values
    /// only inside provider dispatch.
    ///
    /// Asynchronous because projecting a credential stages it into Harn's
    /// keyring through a helper process, which blocks for as long as the
    /// system keychain takes to authorize it (bc#6609).
    @MainActor
    static func build(
        providerName: String? = nil,
        modelName: String? = nil,
        includeEscalationCandidates: Bool = false,
        credentialProjector: any HarnProviderCredentialProjecting = HarnProviderCredentialBroker.shared,
        credentialResolver: ProviderCredentialResolver? = nil,
        projectRoot: String? = nil,
        requestLimitSeconds: Int = defaultRequestLimitSeconds
    ) async -> [String: String] {
        await resolve(
            providerName: providerName,
            modelName: modelName,
            includeEscalationCandidates: includeEscalationCandidates,
            credentialProjector: credentialProjector,
            credentialResolver: credentialResolver,
            projectRoot: projectRoot,
            requestLimitSeconds: requestLimitSeconds
        ).environment
    }

    /// Side-effect-free route projection for product chrome. Credential values
    /// are inspected through the same precedence logic as execution but are not
    /// staged or returned.
    ///
    /// Stays synchronous: `RouteOnlyCredentialProjector` is pure, so this path
    /// reaches neither a helper process nor the keychain.
    @MainActor
    static func route(providerName: String? = nil, modelName: String? = nil, projectRoot: String? = nil) -> Route {
        routeResolution(providerName: providerName, modelName: modelName, projectRoot: projectRoot).route
    }

    /// The same route projection as chrome, with only noncredential facts
    /// retained for Harn's policy decision.
    @MainActor
    static func admissionContext(
        privacy: PrivacyProfile, providerName: String? = nil, modelName: String? = nil, projectRoot: String? = nil
    ) -> Resolution {
        let resolution = routeResolution(providerName: providerName, modelName: modelName, projectRoot: projectRoot)
        return Resolution(
            environment: HarnVMBridge.inferenceAdmissionEnvironment(
                extra: resolution.environment, privacy: privacy
            ),
            route: resolution.route
        )
    }

    @MainActor
    private static func routeResolution(providerName: String?, modelName: String?, projectRoot: String?) -> Resolution {
        let projector = RouteOnlyCredentialProjector()
        let inputs = gatherInputs(
            providerName: providerName,
            modelName: modelName,
            includeEscalationCandidates: false,
            credentialResolver: nil,
            projectRoot: projectRoot
        )
        return assemble(
            inputs: inputs,
            projectedCredentials: projector.references(for: inputs.providerCredentials)
        )
    }

    /// Whether each keyed catalog provider's credential can serve a turn.
    ///
    /// Answered through the same precedence ladder `resolve` runs, so a status
    /// indicator and a turn cannot disagree about whether a provider is
    /// configured. Asking `SecretsManager` whether a value is stored is a
    /// different question with two known wrong answers: it is blind to the
    /// process environment and the project environment file, which both
    /// outrank storage, and it reports a stored value as ready on a machine
    /// where projection will drop it.
    ///
    /// Synchronous and side-effect-free for the same reason `route` is: this
    /// is product chrome. It never stages a credential and never reaches the
    /// keyring. What it cannot see is a projection that is enabled and then
    /// fails at run time; the pane's own healthcheck is the answer to that,
    /// because confirming a key really works requires calling the provider.
    @MainActor
    static func credentialReadiness(
        keychainDisabled: Bool = HarnProviderCredentialBroker.isCredentialProjectionDisabled(),
        credentialResolver: ProviderCredentialResolver? = nil,
        projectRoot: String? = nil,
        secrets: SecretsManager = .shared
    ) -> [String: CredentialReadiness] {
        let providers = ProviderRegistry.shared.providers().filter(\.requiresAPIKey)
        let resolved = resolvedProviderCredentials(
            candidates: providers,
            selectedProvider: "",
            secrets: secrets,
            dotenv: secrets.loadedDotEnvFile(projectRoot: projectRoot),
            resolver: credentialResolver
        )
        var readiness: [String: CredentialReadiness] = [:]
        for provider in providers {
            let name = provider.name.lowercased()
            guard let credential = resolved.byProvider[name] else {
                readiness[name] = .absent
                continue
            }
            readiness[name] = !HarnProviderCredentialBroker.isCredentialEligibleForProjection(
                credential.value, keychainDisabled: keychainDisabled
            )
                ? .blockedByDisabledCredentialAccess(credential.supply)
                : .usable(credential.supply)
        }
        return readiness
    }

    @MainActor
    static func configuredHostedProviderIDs(projectRoot: String?) -> [String] {
        credentialReadiness(projectRoot: projectRoot).compactMap { name, value in
            if case .usable = value { return name }
            return nil
        }.sorted()
    }

    /// Resolve both the launch environment and the user-facing route fact in
    /// one operation. Product chrome and turn execution consume this same
    /// decision rather than independently guessing whether supply is local,
    /// or direct.
    @MainActor
    static func resolve(
        providerName: String? = nil,
        modelName: String? = nil,
        includeEscalationCandidates: Bool = false,
        modelSource: ModelSource = .liveProvider,
        secrets: SecretsManager? = nil,
        credentialProjector: any HarnProviderCredentialProjecting = HarnProviderCredentialBroker.shared,
        credentialResolver: ProviderCredentialResolver? = nil,
        projectRoot: String? = nil,
        requestLimitSeconds: Int = defaultRequestLimitSeconds
    ) async -> Resolution {
        var inputs = gatherInputs(
            providerName: providerName,
            modelName: modelName,
            includeEscalationCandidates: modelSource.requiresLiveProvider
                && includeEscalationCandidates,
            credentialResolver: credentialResolver,
            secrets: secrets,
            projectRoot: projectRoot
        )
        if !modelSource.requiresLiveProvider {
            // Preserve the catalog-owned provider/model launch projection, but
            // do not stage credentials a fixture cannot use.
            let projected = assemble(inputs: inputs, projectedCredentials: [:])
            return Resolution(
                environment: projected.environment,
                route: Route(
                    modelID: projected.route.modelID,
                    catalogProvider: projected.route.catalogProvider,
                    runtimeProvider: projected.route.runtimeProvider,
                    supply: .fixture,
                    explanation: String(localized: "Responses come from the configured fixture.")
                )
            )
        }
        // Narrowing the candidate set is an optimization, and an optimization
        // must never turn a runnable configuration into an unrunnable one. If
        // the selected provider needs a key and the host could not resolve one,
        // the narrow environment carries no provider at all and Harn starts the
        // turn with nothing to dispatch to. Widen instead: some other keyed
        // provider is what lets the turn happen (bc#6651).
        //
        // Deliberately keyed on the *selected* provider, not on the credential
        // dictionary being empty — a local provider resolves zero credentials
        // and is perfectly runnable, and widening for it would restage the
        // whole catalog for someone who never needed a key.
        if !includeEscalationCandidates,
           !inputs.selectedProviderNeedsNoKey,
           inputs.selectedCredentialEnvKey == nil {
            inputs = gatherInputs(
                providerName: providerName,
                modelName: modelName,
                includeEscalationCandidates: true,
                credentialResolver: credentialResolver,
                secrets: secrets,
                projectRoot: projectRoot
            )
        }
        let projectedCredentials = await credentialProjector.projectedReferences(
            for: inputs.providerCredentials
        )
        return assemble(
            inputs: inputs,
            projectedCredentials: projectedCredentials,
            sdkEnvironment: inputs.sdkEnvironment,
            requestLimitSeconds: requestLimitSeconds
        )
    }

    @MainActor
    private static func gatherInputs(
        providerName: String?,
        modelName: String?,
        includeEscalationCandidates: Bool,
        credentialResolver: ProviderCredentialResolver?,
        secrets: SecretsManager? = nil,
        projectRoot: String? = nil
    ) -> Inputs {
        let secrets = secrets ?? SecretsManager.shared
        let registry = ModelRegistry.shared
        let selectedProvider = providerName ?? registry.selectedModel.provider.harnName
        let candidateProviders = includeEscalationCandidates
            ? ProviderRegistry.shared.providers()
            : ProviderRegistry.shared.providers().filter {
                $0.name.caseInsensitiveCompare(selectedProvider) == .orderedSame
            }
        let dotenvFile = secrets.loadedDotEnvFile(projectRoot: projectRoot)
        let dotenv = dotenvFile?.values ?? [:]
        let credentialSelection = resolvedProviderCredentials(
            candidates: candidateProviders,
            selectedProvider: selectedProvider,
            secrets: secrets,
            dotenv: dotenvFile,
            resolver: credentialResolver
        )
        return Inputs(
            selectedProvider: selectedProvider,
            selectedModel: modelName ?? registry.selectedModel.id,
            providerCredentials: credentialSelection.credentials,
            sdkEnvironment: CredentialPrecedence.resolveIndependent(
                envKeys: candidateProviders.flatMap(\.credentialEnvKeys),
                processEnvironment: ProcessInfo.processInfo.environment,
                dotenv: dotenv
            ).mapValues(\.value),
            selectedCredentialEnvKey: credentialSelection.selectedEnvKey,
            selectedProviderNeedsNoKey: ProviderRegistry.shared.provider(
                named: selectedProvider
            )?.requiresAPIKey == false,
            catalogProvider: ProviderRegistry.shared.provider(named: selectedProvider)
        )
    }

    /// Direct supply means the selected provider can be called with what the
    /// host just projected. A provider that needs no key qualifies outright;
    /// one that needs a key qualifies only if its reference survived
    /// projection.
    private static func hasDirectSupply(
        inputs: Inputs,
        projectedCredentials: [String: String]
    ) -> Bool {
        guard let selectedCredentialEnvKey = inputs.selectedCredentialEnvKey else {
            return inputs.selectedProviderNeedsNoKey
        }
        return projectedCredentials[selectedCredentialEnvKey] != nil
    }

    @MainActor
    private static func assemble(
        inputs: Inputs,
        projectedCredentials: [String: String],
        sdkEnvironment: [String: String] = [:],
        requestLimitSeconds: Int = defaultRequestLimitSeconds
    ) -> Resolution {
        var env: [String: String] = [:]
        env["HARN_LLM_PROVIDER"] = inputs.selectedProvider
        env["HARN_LLM_MODEL"] = inputs.selectedModel
        env.merge(projectedCredentials) { _, projected in projected }
        // Independent SDK inputs bypass API-key staging. Fixture callers omit
        // this environment; Harn owns the SDK's request-time authentication.
        env.merge(sdkEnvironment) { projected, _ in projected }
        if inputs.selectedProvider == "ollama" {
            env["OLLAMA_HOST"] = OllamaRuntimeSettings.resolvedBaseURL(
                environment: env, inheritedEnvironment: ProcessInfo.processInfo.environment
            )
        }
        if let localBaseURL = LocalLLMSettings.configuredBaseURL() {
            env[LocalLLMSettings.baseURLEnvKey] = localBaseURL
        }
        let route = makeRoute(
            modelID: inputs.selectedModel,
            providerName: inputs.selectedProvider,
            catalogProvider: inputs.catalogProvider,
            hasDirectSupply: hasDirectSupply(inputs: inputs, projectedCredentials: projectedCredentials),
            serverHost: otherComputer(serving: inputs.catalogProvider, environment: env)
        )
        // Harn gives a model on this Mac its own, longer limit. A session reads
        // only what this environment names, so a limit set for Burin goes along.
        let runsHere = route.supply == .local && route.serverHost == nil
        env["HARN_LLM_TIMEOUT"] = runsHere
            ? ProcessInfo.processInfo.environment["HARN_LLM_TIMEOUT"] : String(requestLimitSeconds)
        return Resolution(environment: env, route: route)
    }

    @MainActor
    private static func resolvedProviderCredentials(
        candidates: [ProviderRegistry.Provider],
        selectedProvider: String,
        secrets: SecretsManager,
        dotenv: CredentialPrecedence.LoadedDotEnv?,
        resolver: ProviderCredentialResolver?
    ) -> ResolvedCredentialSet {
        var credentials: [String: String] = [:]
        var selectedEnvKey: String?
        var byProvider: [String: ResolvedCredential] = [:]
        for provider in candidates where provider.requiresAPIKey {
            let resolved = if let resolver {
                resolver(provider, secrets, dotenv)
            } else {
                credential(for: provider, secrets: secrets, dotenv: dotenv)
            }
            guard let resolved else { continue }
            credentials[resolved.envKey] = resolved.value
            byProvider[provider.name.lowercased()] = resolved
            if provider.name.caseInsensitiveCompare(selectedProvider) == .orderedSame {
                selectedEnvKey = resolved.envKey
            }
        }
        return ResolvedCredentialSet(
            credentials: credentials,
            selectedEnvKey: selectedEnvKey,
            byProvider: byProvider
        )
    }

    /// Everything one pass over the catalog resolved: the flat environment the
    /// session declares, the selected provider's key, and the per-provider
    /// answer product chrome reports.
    private struct ResolvedCredentialSet {
        let credentials: [String: String]
        let selectedEnvKey: String?
        let byProvider: [String: ResolvedCredential]
    }

    /// The host in the provider's server address, unless it is this Mac.
    private static func otherComputer(
        serving provider: ProviderRegistry.Provider?, environment: [String: String]
    ) -> String? {
        let inherited = ProcessInfo.processInfo.environment.merging(environment) { _, launched in launched }
        guard let address = provider?.resolvedBaseURL(environment: inherited) else { return nil }
        let host = URLComponents(string: address.contains("://") ? address : "http://\(address)")?.host
        // An address nobody can read is not proof that the work stays here.
        guard !LocalAgentSessionLocatorTrustGate.isLoopbackHost(host) else { return nil }
        return host ?? address
    }

    private static func makeRoute(
        modelID: String,
        providerName: String,
        catalogProvider: ProviderRegistry.Provider?,
        hasDirectSupply: Bool,
        serverHost: String?
    ) -> Route {
        let displayName = catalogProvider?.displayName ?? providerName
        if catalogProvider?.classification.lowercased() == "local" {
            return Route(
                modelID: modelID,
                catalogProvider: providerName,
                runtimeProvider: providerName,
                supply: .local,
                explanation: serverHost.map { String(localized: "Runs on \($0), not on this Mac.") }
                    ?? String(localized: "Runs on the local \(displayName) provider."),
                serverHost: serverHost
            )
        }
        if hasDirectSupply {
            return Route(
                modelID: modelID,
                catalogProvider: providerName,
                runtimeProvider: providerName,
                supply: .direct,
                explanation: String(localized: "Uses your \(displayName) provider configuration.")
            )
        }
        return Route(
            modelID: modelID,
            catalogProvider: providerName,
            runtimeProvider: providerName,
            supply: .unavailable,
            explanation: String(localized: "No provider credential is available.")
        )
    }

    @MainActor
    private static func credential(
        for provider: ProviderRegistry.Provider,
        secrets: SecretsManager,
        dotenv: CredentialPrecedence.LoadedDotEnv?
    ) -> ResolvedCredential? {
        for envKey in provider.authEnvKeys {
            if let value = ProcessInfo.processInfo.environment[envKey], !value.isEmpty {
                return ResolvedCredential(envKey: envKey, value: value, supply: .processEnvironment)
            }
        }
        for envKey in provider.authEnvKeys {
            if let dotenv, let value = dotenv.values[envKey], !value.isEmpty {
                return ResolvedCredential(
                    envKey: envKey,
                    value: value,
                    supply: .environmentFile(path: dotenv.path)
                )
            }
        }
        guard let envKey = provider.authEnvKeys.first,
              let value = storedCredential(for: provider.name, secrets: secrets),
              !value.isEmpty else {
            return nil
        }
        return ResolvedCredential(envKey: envKey, value: value, supply: .saved)
    }

    /// SecretsManager owns credential-source precedence. ProviderRegistry owns
    /// provider-to-env-name mapping; this switch never repeats that table.
    @MainActor
    private static func storedCredential(
        for providerName: String,
        secrets: SecretsManager
    ) -> String? {
        guard let provider = LLMProviderType.fromRegistryName(providerName) else { return nil }
        switch provider {
        case .anthropic:
            return secrets.anthropicAPIKey
        case .openai:
            return secrets.openAIAPIKey
        case .openrouter:
            return secrets.openRouterAPIKey
        case .vercelAIGateway:
            return secrets.vercelAIGatewayAPIKey
        case .huggingface:
            return secrets.huggingFaceAPIKey
        case .together:
            return secrets.togetherAIAPIKey
        case .dashscope:
            return secrets.dashScopeAPIKey
        case .fireworks:
            return secrets.fireworksAPIKey
        case .moonshot:
            return secrets.moonshotAPIKey
        case .deepinfra:
            return secrets.deepInfraAPIKey
        case .sambanova:
            return secrets.sambaNovaAPIKey
        case .ollama, .llamacpp, .local, .mlx:
            return nil
        case .baseten, .bedrock, .cerebras, .cohere, .deepseek, .gemini, .groq,
             .inception, .minimax, .mistral, .nvidia, .vertex, .xai, .zai:
            return BurinCredentialClient.shared.cachedValue(for: provider.credentialAccount)
        }
    }
}

struct RouteOnlyCredentialProjector: HarnProviderCredentialProjecting {
    var keychainDisabled: Bool = HarnProviderCredentialBroker.isCredentialProjectionDisabled()

    func references(for credentials: [String: String]) -> [String: String] {
        return credentials.filter {
            HarnProviderCredentialBroker.isCredentialEligibleForProjection($0.value, keychainDisabled: keychainDisabled)
        }.mapValues { _ in "route-only" }
    }
}
