//
//  FirstRunGauntlet+CredentialStage.swift
//  BurinCore
//
//  The stage that reproduces "settings say the key is loaded, the session gets
//  nothing".
//
//  A provider credential reaches a session in two steps: the host discovers a
//  value, then `HarnProviderCredentialBroker` stages it into the selected durable store and
//  hands back an opaque reference. Only the reference travels in the session
//  environment. The broker's return type still fails *quietly* — on a staging
//  failure it returns a dictionary with the credential simply missing — so a
//  broken second step used to look like a first run with no keys. `project`
//  now partitions granted references from omissions, so a staging failure,
//  the hermetic keychain-disabled contract, and a true empty discovery are
//  different shapes. `lastStagingFailureReason` still carries the helper's
//  redacted stderr.
//
//  This stage checks the two steps separately and fails loudly on the
//  combination that defines the defect: something was discovered, nothing was
//  granted.
//

import Foundation

extension FirstRunGauntlet {

    /// Namespace kept distinct from `burin.provider_auth` so a probe never
    /// collides with, or outlives, the operator's real staged credentials.
    private static let probeNamespace = "burin.first_run_gauntlet"
    private static let probeEnvKey = "BURIN_FIRST_RUN_GAUNTLET_PROBE"

    func probeCredentialGrant(context: inout FirstRunGauntletContext) async -> StageOutcome {
        if let provider = keylessLocalProvider() {
            context.grantedProviders = []
            return .pass(
                "\(provider.name) requires no credential grant; the local turn must establish its own result",
                facts: [
                    "requested_provider": provider.name,
                    "credential_required": "false",
                    "credential_grant_status": "not_required",
                    "granted_count": "0"
                ]
            )
        }
        let mechanism = await probeProjectionMechanism()
        if mechanism.status != .passed {
            return mechanism
        }

        let discovery: CredentialDiscovery
        do {
            discovery = try discoverProviderCredentials()
        } catch let error as CredentialPrecedence.SourceError {
            return .fail(
                .credentialSourceUnreadable,
                error.typedReason + "; nothing below it was consulted, so no other provider's key "
                    + "could stand in for the one this source was meant to supply",
                facts: mechanism.facts.merging(["credential_source_error": error.typedReason]) { first, _ in first }
            )
        } catch {
            return .fail(.gauntletSetupFailed, "credential discovery threw: \(error)", facts: mechanism.facts)
        }
        guard !discovery.envKeysByProvider.isEmpty else {
            return .skip(
                .noCredentialDiscoverable,
                "no provider credential is visible through the tiers this surface reaches "
                    + "(process environment, explicit --env-file, project .env, user .env); "
                    + "the app's durable store is out of reach",
                facts: mechanism.facts
                    .merging(discovery.facts) { first, _ in first }
                    .merging(["granted_count": "0"]) { first, _ in first }
            )
        }

        // Deliberately NOT `HarnProviderCredentialBroker.shared`. The shared
        // broker stages into `burin.provider_auth`, the namespace the IDE
        // resolves at provider time, and staged credentials are durable on
        // purpose. Projecting the operator's keys through it would overwrite
        // whatever the app had staged — so a diagnostic run could silently
        // change which key the product uses. This broker writes to the
        // gauntlet's own namespace and deletes what it wrote.
        let broker = HarnProviderCredentialBroker(referenceNamespace: Self.probeNamespace)
        let projection = await broker.projectedOutcome(for: discovery.valuesByEnvKey)
        let granted = projection.granted
        let grantedProviders = discovery.envKeysByProvider
            .filter { granted[$0.value] != nil }
            .keys
            .sorted()

        var facts = mechanism.facts.merging(discovery.facts) { first, _ in first }
        facts["granted_count"] = String(grantedProviders.count)
        facts["granted_providers"] = grantedProviders.joined(separator: ",")
        if let reason = broker.lastStagingFailureReason {
            facts["projection_failure_reason"] = reason
        }
        context.grantedProviders = Set(grantedProviders)
        context.projectedCredentialEnvironment = granted

        if grantedProviders.isEmpty {
            return .fail(
                .credentialsDiscoveredButNoneGranted,
                "\(discovery.envKeysByProvider.count) provider credential(s) were discovered "
                    + "(\(discovery.envKeysByProvider.keys.sorted().joined(separator: ", "))) "
                    + "but none survived projection into a session grant",
                facts: facts
            )
        }

        return .pass(
            "\(grantedProviders.count) of \(discovery.envKeysByProvider.count) discovered provider "
                + "credential(s) projected into session grants (\(grantedProviders.joined(separator: ", ")))",
            facts: facts
        )
    }

    /// Admit only the opaque references produced by the credential stage.
    /// This second fail-closed boundary keeps a future raw-value regression
    /// from relying on `HarnVMBridge.harnProcessEnvironment` to discard it.
    func liveCredentialEnvironment(context: FirstRunGauntletContext) -> [String: String] {
        context.projectedCredentialEnvironment.filter { _, reference in
            reference.hasPrefix(HarnProviderCredentialBroker.referencePrefix)
        }
    }

    /// Delete the run-scoped references after the live stage has consumed
    /// them. The old stage-local cleanup ran before that consumer and turned a
    /// successful credential projection into a provider call with no key.
    func cleanUpCredentialGrant(context: inout FirstRunGauntletContext) {
        guard !context.projectedCredentialEnvironment.isEmpty else { return }
        let broker = HarnProviderCredentialBroker(referenceNamespace: Self.probeNamespace)
        broker.delete(references: context.projectedCredentialEnvironment.values)
        context.projectedCredentialEnvironment = [:]
    }

    /// Stage a synthetic value through the real broker and require a reference
    /// back.
    ///
    /// This is the mechanism check, and it holds whether or not the operator has
    /// any provider configured: a machine whose keyring helper is broken fails
    /// here even on a first run with no keys. The value is generated per run and
    /// deleted afterwards, so nothing durable is left behind and no real
    /// credential is involved.
    ///
    /// The probe account name deliberately contains the namespace separator,
    /// because that is what bc#6651 turns on: account names reach the generated
    /// Harn program through a JSON string literal, and a `/` escaped as `\/`
    /// addresses a key that was never written.
    private func probeProjectionMechanism() async -> StageOutcome {
        // Which durable store this host resolved, recorded on every arm below.
        // Attached here rather than at the end of the stage because the arm
        // that needs it most is the failing one: a grant that could not stage
        // reads completely differently depending on the backend, and the
        // failure this replaces blamed a dismissed system dialog on hosts with
        // no dialog to dismiss.
        let backend = ["secret_backend": HarnSecretStoreResolver.activeBackendName()]
        let broker = HarnProviderCredentialBroker(referenceNamespace: Self.probeNamespace)
        let probeValue = "gauntlet-probe-\(UUID().uuidString)"
        let projection = await broker.projectedOutcome(
            for: [Self.probeEnvKey: probeValue]
        )
        // Delete by account name, not by returned reference. On the failure
        // this probe exists to catch, the broker writes the secret and then
        // fails its own verification, returning no reference at all — so
        // cleanup keyed on the reference would skip exactly the case that left
        // something behind.
        defer { deleteStagedAccounts(for: [Self.probeEnvKey], broker: broker) }
        if projection.isKeychainDisabled {
            let explicitOptOut = ProcessInfo.processInfo.environment["BURIN_SKIP_KEYCHAIN"]
            return .skip(
                .keychainDisabledByContract,
                "system credential access is disabled for this process, so credential projection "
                    + "deliberately grants nothing",
                facts: backend.merging([
                    "burin_skip_keychain": explicitOptOut ?? "<unset>",
                    "omission_kind": ProviderCredentialOmissionKind.keychainDisabled.rawValue
                ]) { _, second in second }
            )
        }
        guard let reference = projection.granted[Self.probeEnvKey],
              reference.hasPrefix(HarnProviderCredentialBroker.referencePrefix) else {
            let diagnostic = projection.omitted.first?.reason
                ?? broker.lastStagingFailureReason
                ?? "the broker reported no reason"
            return .fail(
                .credentialProjectionFailed,
                "the credential broker returned no reference for a synthetic probe value, so no real "
                    + "provider key can reach a session either; the staging helper said: \(diagnostic)",
                facts: backend.merging([
                    "projection_failure_reason": diagnostic,
                    "omission_kind": projection.omitted.first?.kind.rawValue ?? "none"
                ]) { _, second in second }
            )
        }
        return .pass(
            "credential projection mechanism healthy",
            facts: backend.merging(["projection_probe": "ok"]) { _, second in second }
        )
    }

    /// Remove whatever this stage staged, addressed the way the broker names
    /// accounts, so cleanup does not depend on the staging having succeeded.
    private func deleteStagedAccounts(
        for envKeys: [String],
        broker: HarnProviderCredentialBroker
    ) {
        let references = envKeys.map { envKey in
            HarnProviderCredentialBroker.referencePrefix
                + Self.probeNamespace + "/" + Self.normalizedAccountName(envKey)
        }
        broker.delete(references: references)
    }

    /// Mirrors the broker's own account-name normalization. Kept in step with
    /// `HarnProviderCredentialBroker.normalizedName`, which is private.
    private static func normalizedAccountName(_ envKey: String) -> String {
        String(envKey.lowercased().map { character in
            character.isASCII && (character.isLetter || character.isNumber) ? character : "_"
        })
    }

    private struct CredentialDiscovery {
        /// Provider name to the auth env key its credential was found under.
        var envKeysByProvider: [String: String] = [:]
        /// Env key to credential value. Never logged, never placed in `facts`.
        var valuesByEnvKey: [String: String] = [:]
        var facts: [String: String] = [:]
    }

    /// Look for provider credentials through the same file-tier search every
    /// Swift host now runs. `ProviderRegistry` owns the provider-to-env-key
    /// table; `CredentialPrecedence` owns the order. The durable store stays
    /// out of reach because it lives in the app target.
    ///
    /// Throws only for a source the operator named that cannot be read; the
    /// candidate walk skips what is absent, as every other host does.
    private func discoverProviderCredentials() throws -> CredentialDiscovery {
        var discovery = CredentialDiscovery()
        let processEnvironment = ProcessInfo.processInfo.environment
        let fileEnvironment = try loadedFileEnvironment(processEnvironment: processEnvironment)
        let requested = options.provider?.trimmingCharacters(in: .whitespacesAndNewlines)

        let candidates = ProviderRegistry.shared.providers().filter { provider in
            guard provider.requiresAPIKey else { return false }
            guard let requested, !requested.isEmpty else { return true }
            return provider.name.caseInsensitiveCompare(requested) == .orderedSame
        }

        for provider in candidates {
            guard let hit = CredentialPrecedence.resolve(
                envKeys: provider.authEnvKeys,
                processEnvironment: processEnvironment,
                dotenv: fileEnvironment
            ) else { continue }
            discovery.envKeysByProvider[provider.name] = hit.envKey
            discovery.valuesByEnvKey[hit.envKey] = hit.value
        }

        discovery.facts["discovered_count"] = String(discovery.envKeysByProvider.count)
        discovery.facts["discovered_providers"] = discovery.envKeysByProvider.keys
            .sorted()
            .joined(separator: ",")
        discovery.facts["discovered_env_keys"] = discovery.envKeysByProvider.values
            .sorted()
            .joined(separator: ",")
        discovery.facts["candidate_provider_count"] = String(candidates.count)
        if let requested, !requested.isEmpty {
            discovery.facts["requested_provider"] = requested
        }
        return discovery
    }

    /// `--env-file` is an exclusive file-tier override and must be readable.
    /// When it is omitted, walk the shared ladder: canonical pointer, the
    /// project `.env` of the root the gauntlet was pointed at and the one it
    /// was launched from, then the user-scope fallback. The fixture copy the
    /// gauntlet works in is deliberately not a root: it is a scratch project
    /// and never holds the operator's `.env`.
    private func loadedFileEnvironment(processEnvironment: [String: String]) throws -> [String: String] {
        if let envFile = options.envFile {
            return try CredentialPrecedence.readDotEnv(at: envFile)
        }
        return CredentialPrecedence.loadFirstDotEnv(
            candidates: CredentialPrecedence.defaultDotEnvCandidates(
                environment: processEnvironment,
                projectRoots: CredentialPrecedence.projectRoots(
                    explicit: options.projectRoot,
                    environment: processEnvironment
                )
            )
        )?.values ?? [:]
    }
}
