//
//  HarnProviderCredentialBroker.swift
//  BurinCore
//
//  Projects host-resolved provider credentials into Harn's native secret
//  provider and returns opaque references for the VM environment.
//

import Foundation
import LSPClient
import Crypto
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let providerCredentialBrokerLogger = BurinLogger(
    subsystem: "com.burin.code",
    category: "HarnProviderCredentialBroker"
)

/// Boundary used by Burin hosts to replace provider credentials with the
/// references Harn resolves only while constructing authorized provider
/// requests.
public protocol HarnProviderCredentialProjecting: Sendable {
    /// Blocking projection. The production conformer runs a Harn helper process
    /// and touches the system keychain, so a call can occupy the calling thread
    /// for the full helper deadline. Never call this from the main actor — use
    /// `projectedReferences(for:)`.
    func references(for credentials: [String: String]) -> [String: String]
}

/// Where blocking credential projection runs.
///
/// Not the cooperative pool: its threads are core-count-bounded, and a
/// projection that sits on an unanswered keychain dialog would starve them.
/// Serial, so concurrent callers cannot stack overlapping keychain prompts.
private let credentialProjectionQueue = DispatchQueue(
    label: "com.burin.code.harn-provider-credential-projection"
)

extension HarnProviderCredentialProjecting {
    /// Project credentials to opaque references without blocking the caller's
    /// executor.
    ///
    /// Main-actor callers must use this. `references(for:)` blocks until the
    /// helper exits or its deadline expires, and a keychain authorization
    /// dialog holds the helper for exactly that long — on the main thread that
    /// is a beachball behind a stack of system dialogs (bc#6609).
    public func projectedReferences(
        for credentials: [String: String]
    ) async -> [String: String] {
        await withCheckedContinuation { continuation in
            credentialProjectionQueue.async {
                continuation.resume(returning: references(for: credentials))
            }
        }
    }
}

/// Host-side projection into Harn's provider-auth secret chain.
///
/// Burin owns credential-source precedence. Harn owns reference syntax and
/// provider-time resolution. Default Keychain-backed launches transfer keys
/// into runtime memory; explicit durable chains use a helper's stdin. Only
/// opaque references reach ACP payloads and the agent-visible VM.
public final class HarnProviderCredentialBroker: @unchecked Sendable,
    HarnProviderCredentialProjecting {

    public static let shared = HarnProviderCredentialBroker()
    public static let referencePrefix = "harn-secret://"

    static let secretNamespace = "harn.provider_auth"
    static let defaultReferenceNamespace = "burin.provider_auth"

    static let stageProgram = """
    const items = json_parse(harness.stdio.read_stdin() ?? "{}")
    for {key, value} in items.entries() {
      harness.secrets.write(key, value)
    }
    """

    static let deleteProgram = """
    const keys = json_parse(harness.stdio.read_stdin() ?? "[]")
    for key in keys {
      harness.secrets.delete(key)
    }
    """

    /// Only synthetic, freshly reserved probe entries belong in this program.
    static let readinessProgram = """
    const items = json_parse(harness.stdio.read_stdin() ?? "{}")
    for {key, value} in items.entries() {
      try {
        harness.secrets.write(key, value)
        assert(harness.secrets.read(key) == value, "credential store probe readback failed")
      } finally {
        harness.secrets.delete(key)
      }
    }
    """

    private let stageCredentials: @Sendable ([String: String]) -> CredentialHelperResult
    private let deleteCredentials: @Sendable ([String]) -> CredentialHelperResult
    private let keychainDisabled: @Sendable () -> Bool
    private let referenceNamespace: String
    private let lock = NSLock()
    /// Per-process proof that the current credential bytes were staged. Only
    /// digests are retained; repeated session launches avoid another helper
    /// process while credential rotation still restages the changed value.
    private var stagedDigests: [String: String] = [:]
    private var lastFailureReason: String?

    /// Why the most recent projection dropped its credentials, or `nil` when
    /// the last projection succeeded.
    ///
    /// Prefer `project` / `projectedOutcome` when the caller must tell a
    /// dropped key from an absent one. This side channel remains for
    /// diagnostics that already know a grant was expected. The string is the
    /// helper's redacted stderr; see `CredentialHelperResult`.
    public var lastStagingFailureReason: String? {
        lock.withLock { lastFailureReason }
    }

    public convenience init() {
        self.init(referenceNamespace: Self.defaultReferenceNamespace)
    }

    convenience init(
        referenceNamespace: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let backend = HarnSecretStoreResolver.helperBackend(environment: environment)
        let requestedChain = environment["HARN_SECRET_PROVIDERS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let usesEnvironment = HarnSessionSecretMemory.chainNamesEnvironment(environment)
        let defaultKeyring: Bool
        if case .keyring = backend {
            defaultKeyring = requestedChain.isEmpty
        } else {
            defaultKeyring = false
        }
        // A helper's Keychain approval does not authorize the Agent executable.
        // Keep host-resolved keys in memory unless a durable chain was requested.
        if usesEnvironment || defaultKeyring {
            let memory = HarnSessionSecretMemory.shared
            self.init(
                referenceNamespace: referenceNamespace,
                stageCredentials: { credentials in
                    memory.grant(credentials)
                    return .succeeded
                },
                deleteCredentials: { accounts in
                    memory.revoke(accounts)
                    return .succeeded
                },
                keychainDisabled: { !usesEnvironment && CredentialService.isKeychainDisabled() }
            )
            return
        }
        let binaryPath = HarnVMBridge.findHarnBinary(config: HarnVMConfig())
        self.init(
            referenceNamespace: referenceNamespace,
            stageCredentials: { credentials in
                guard let binaryPath else {
                    return .failed(reason: "no Harn binary was found to stage credentials with")
                }
                // Every helper in this closure is handed the raw credential
                // values as redaction material, so nothing it reports back can
                // contain one even if a future Harn interpolates an argument.
                let secrets = Array(credentials.values)
                let expected = Self.verificationExpectedDigests(for: credentials)
                let alreadyStaged = Self.runHarn(
                    binaryPath: binaryPath,
                    program: Self.verificationProgram,
                    input: expected,
                    redacting: secrets,
                    backend: backend
                )
                if alreadyStaged.succeeded { return .succeeded }
                let written = Self.runHarn(
                    binaryPath: binaryPath,
                    program: Self.stageProgram,
                    input: credentials,
                    redacting: secrets,
                    backend: backend
                )
                let verified = Self.runHarn(
                    binaryPath: binaryPath,
                    program: Self.verificationProgram,
                    input: expected,
                    redacting: secrets,
                    backend: backend
                )
                if verified.succeeded { return .succeeded }
                // The write's own diagnostic is the useful one when it failed;
                // otherwise the write claimed success and read-back disagreed,
                // which is the shape bc#6651 had.
                return written.succeeded
                    ? .failed(
                        reason: "staging reported success but read-back verification failed: "
                            + (verified.reason ?? "no helper output")
                    )
                    : .failed(reason: written.reason ?? "no helper output")
            },
            deleteCredentials: { accounts in
                guard let binaryPath else {
                    return .failed(reason: "no Harn binary was found to delete credentials with")
                }
                // Account names only; there is no credential value to redact.
                return Self.runHarn(
                    binaryPath: binaryPath,
                    program: Self.deleteProgram,
                    input: accounts,
                    redacting: [],
                    backend: backend
                )
            },
            keychainDisabled: CredentialService.isKeychainDisabled
        )
    }

    init(
        referenceNamespace: String = HarnProviderCredentialBroker.defaultReferenceNamespace,
        stageCredentials: @escaping @Sendable ([String: String]) -> CredentialHelperResult,
        deleteCredentials: @escaping @Sendable ([String]) -> CredentialHelperResult = { _ in
            .failed(reason: "no credential deletion helper is configured")
        },
        keychainDisabled: @escaping @Sendable () -> Bool = { false }
    ) {
        self.referenceNamespace = referenceNamespace
        self.stageCredentials = stageCredentials
        self.deleteCredentials = deleteCredentials
        self.keychainDisabled = keychainDisabled
    }

    public func references(for credentials: [String: String]) -> [String: String] {
        project(credentials).granted
    }

    /// The environment provider grants in session memory and never touches a
    /// system store, so disabling that store does not disable this supply.
    public static func isCredentialProjectionDisabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !HarnSessionSecretMemory.chainNamesEnvironment(environment)
            && SystemCredentialAccessPolicy.isDisabled(environment: environment)
    }

    /// Pure eligibility shared by route previews and credential projection.
    /// Passing this check does not prove that staging or inference will succeed.
    public static func isCredentialEligibleForProjection(_ value: String, keychainDisabled: Bool) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && (!keychainDisabled || trimmed.hasPrefix(referencePrefix))
    }

    /// Partitioned projection: granted references versus omitted keys.
    /// A staging failure and an absent key are different shapes.
    public func project(_ credentials: [String: String]) -> ProviderCredentialProjection {
        var granted: [String: String] = [:]
        var omitted: [ProviderCredentialOmission] = []
        var rawByAccount: [String: String] = [:]
        var accountByEnvKey: [String: String] = [:]
        let accessDisabled = keychainDisabled()

        for (envKey, credential) in credentials {
            let trimmed = credential.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                omitted.append(ProviderCredentialOmission(
                    envKey: envKey,
                    kind: .emptyValue,
                    reason: "credential value was empty"
                ))
                continue
            }
            if trimmed.hasPrefix(Self.referencePrefix) {
                granted[envKey] = trimmed
                continue
            }
            guard Self.isCredentialEligibleForProjection(trimmed, keychainDisabled: accessDisabled) else {
                omitted.append(ProviderCredentialOmission(
                    envKey: envKey, kind: .keychainDisabled,
                    reason: "system credential access is disabled for this process"
                ))
                continue
            }
            let account = "\(referenceNamespace)/\(normalizedName(envKey))"
            rawByAccount[account] = trimmed
            accountByEnvKey[envKey] = account
        }

        // `BURIN_SKIP_KEYCHAIN` is the cross-surface hermetic-run contract.
        // Existing opaque references are safe to forward, but raw environment
        // or dotenv credentials must not be staged into Harn's native keyring.
        if accessDisabled {
            return ProviderCredentialProjection(granted: granted, omitted: omitted)
        }

        let staged: CredentialHelperResult = lock.withLock {
            let pending = rawByAccount.filter { account, credential in
                stagedDigests[account] != Self.digest(credential)
            }
            if !pending.isEmpty {
                let result = stageCredentials(pending)
                guard result.succeeded else {
                    lastFailureReason = result.reason ?? "no helper output"
                    return result
                }
            }
            for (account, credential) in pending {
                stagedDigests[account] = Self.digest(credential)
            }
            lastFailureReason = nil
            return .succeeded
        }
        guard staged.succeeded else {
            let reason = staged.reason ?? "no helper output"
            providerCredentialBrokerLogger.error(
                "Provider credential projection failed; omitting raw credentials from the Harn "
                    + "environment. Helper diagnostic: \(reason)"
            )
            for envKey in accountByEnvKey.keys.sorted() {
                omitted.append(ProviderCredentialOmission(
                    envKey: envKey,
                    kind: .stagingFailed,
                    reason: reason
                ))
            }
            return ProviderCredentialProjection(granted: granted, omitted: omitted)
        }

        for (envKey, account) in accountByEnvKey {
            granted[envKey] = "\(Self.referencePrefix)\(account)"
        }
        return ProviderCredentialProjection(granted: granted, omitted: omitted)
    }

    public func projectedOutcome(
        for credentials: [String: String]
    ) async -> ProviderCredentialProjection {
        await withCheckedContinuation { continuation in
            credentialProjectionQueue.async {
                continuation.resume(returning: self.project(credentials))
            }
        }
    }

    /// Test cleanup for synthetic broker entries. Production credentials are
    /// intentionally durable so provider dispatch survives app restarts.
    @discardableResult
    func delete(references: some Sequence<String>) -> Bool {
        let accounts = references.compactMap { reference -> String? in
            guard reference.hasPrefix(Self.referencePrefix) else { return nil }
            return String(reference.dropFirst(Self.referencePrefix.count))
        }
        return accounts.isEmpty || lock.withLock {
            guard deleteCredentials(accounts).succeeded else { return false }
            for account in accounts {
                stagedDigests.removeValue(forKey: account)
            }
            return true
        }
    }

    private func normalizedName(_ envKey: String) -> String {
        let normalized = envKey.lowercased().map { character in
            character.isASCII && (character.isLetter || character.isNumber)
                ? character
                : "_"
        }
        return String(normalized)
    }

    /// Run one credential helper and report why it failed.
    ///
    /// `redacting` is the set of raw credential values this invocation handles.
    /// Every one of them is stripped from the captured stderr before it leaves
    /// this function, so a helper diagnostic can be logged without auditing
    /// each Harn release's error strings first.
    ///
    /// stdout stays on `nullDevice` deliberately. These three programs print
    /// nothing, so capturing it would add a channel a future `print` could push
    /// a secret through, in exchange for no diagnostic.
    static func runHarn<Input: Encodable>(
        binaryPath: String,
        program: String,
        input: Input,
        redacting secrets: [String] = [],
        backend: CredentialHelperBackend = .keyring,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        deadlineSeconds: Double = helperDeadlineSeconds
    ) -> CredentialHelperResult {
        // Refuse a chain this broker cannot serve before spending a helper
        // launch on it, and say so. Falling back to the default here would put
        // the caller's override back where it was: discarded without a word.
        if let refusal = prepareBackend(backend, inheritedEnvironment: inheritedEnvironment) {
            return refusal
        }
        guard let data = try? JSONEncoder().encode(input) else {
            return .failed(reason: "the credential payload could not be encoded for the helper")
        }
        let process = Process()
        let stdin = Pipe()
        let stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: binaryPath)
        process.arguments = [
            "run",
            "--environment-policy",
            "isolated",
            "-e",
            program
        ]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = brokerEnvironment(backend: backend, inherited: inheritedEnvironment)
        process.standardInput = stdin
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr

        // Drain stderr while the helper runs. A helper that fills the pipe
        // buffer and then blocks on its own write would otherwise be read as a
        // deadline hang, turning a diagnostic into a new defect.
        let collected = HelperOutputCollector()
        let readers = HarnPipeReaderSet()
        readers.start(
            handle: stderr.fileHandleForReading,
            label: "harn-provider-credential-helper.stderr",
            onData: { collected.append($0) }
        )

        // Process termination can precede the final read. Only the reader owns
        // its descriptor close, including when a descendant keeps stderr open.
        func finished(_ result: () -> CredentialHelperResult) -> CredentialHelperResult {
            Self.finishHelper(readers: readers, result: result) {
                collected.drain(secrets: secrets)
            }
        }

        // Wait on the child's own termination signal rather than polling
        // `isRunning`. A poll loop burns a core for the whole wait and still
        // wakes up to a tenth of a second late; this returns the instant the
        // helper exits.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        // It may stop reading before the last write.
        ProcessSignalSupport.ignoreSIGPIPE()
        do {
            try ChildProcessLaunch.launch(process)
            try stdin.fileHandleForWriting.write(contentsOf: data)
            try stdin.fileHandleForWriting.close()
        } catch {
            try? stdin.fileHandleForWriting.close()
            // A failed launch has no child to close the pipe's write end.
            try? stderr.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            // `error` describes the launch attempt (path, errno). The payload
            // never reached the child, so it cannot appear here.
            return finished { .failed(reason: "the credential helper could not be launched: \(error)") }
        }

        guard waitForHelperExit(process, exited: exited, deadlineSeconds: deadlineSeconds) else {
            return finished {
                .failed(
                    reason: "the credential helper did not exit within "
                        + "\(Int(deadlineSeconds))s"
                        + Self.appendedDiagnostic(collected.drain(secrets: secrets))
                )
            }
        }
        guard process.terminationStatus == 0 else {
            return finished {
                // `drain` already redacts every value this invocation handled.
                let helperDiagnostic = collected.drain(secrets: secrets)
                let chain = process.environment?["HARN_SECRET_PROVIDERS"] ?? ""
                let named = Self.diagnosedCause(helperDiagnostic.isEmpty ? "the helper printed nothing" : helperDiagnostic,
                    chain: chain,
                    hasPromptIndicators: sessionHasSecretPromptIndicators(in: inheritedEnvironment)
                )
                return .failed(
                    reason: "the credential helper exited with status "
                        + "\(process.terminationStatus): \(named)"
                )
            }
        }
        return finished { .succeeded }
    }

    private static func waitForHelperExit(
        _ process: Process,
        exited: DispatchSemaphore,
        deadlineSeconds: Double
    ) -> Bool {
        if exited.wait(timeout: .now() + deadlineSeconds) == .success { return true }
        process.terminate()
        if exited.wait(timeout: .now() + 1) != .success {
            #if canImport(Darwin)
            let killed = Darwin.kill(process.processIdentifier, SIGKILL) == 0
            #elseif canImport(Glibc)
            let killed = Glibc.kill(process.processIdentifier, SIGKILL) == 0
            #else
            let killed = false
            #endif
            if killed { _ = exited.wait(timeout: .now() + 1) }
        }
        return false
    }

    private static func finishHelper(
        readers: HarnPipeReaderSet,
        result: () -> CredentialHelperResult,
        diagnostic: () -> String
    ) -> CredentialHelperResult {
        readers.joinAll(timeout: helperReaderJoinTimeoutSeconds)
        let outcome = result()
        guard !readers.hasActiveReaders else {
            let prior = outcome.reason.map { $0 + "; " } ?? ""
            return .failed(
                reason: prior + "the credential helper's stderr reader did not finish within "
                    + "\(Int(helperReaderJoinTimeoutSeconds))s; reader completion is unmeasured"
                    + (outcome.succeeded ? appendedDiagnostic(diagnostic()) : "")
            )
        }
        return outcome
    }

    private static func appendedDiagnostic(_ diagnostic: String) -> String {
        diagnostic.isEmpty ? " and wrote nothing to stderr" : ": \(diagnostic)"
    }

    /// How long a projection helper may run before it is torn down. The usual
    /// reason it runs long is an unanswered keychain authorization dialog.
    static let helperDeadlineSeconds: Double = 15
    static let helperReaderJoinTimeoutSeconds: TimeInterval = 1

    /// Which secret chain a helper run talks to.
    ///
    /// Typed rather than a raw environment override so a caller can choose the
    /// backend without also being able to rewrite the namespace, the redaction
    /// contract, or anything else this file owns.
    enum CredentialHelperBackend: Sendable {
        /// Production. Harn's native keyring, the durable store the product
        /// resolves at provider time.
        case keyring

        /// The same private file the native VM resolves through Harn.
        case file(path: String)

        case disabled

        /// Values handed to the child as `HARN_SECRET_<ACCOUNT>` variables.
        ///
        /// Test-only, and named to stay that way. This deliberately breaks the
        /// invariant the rest of this file maintains — that raw values reach
        /// the helper only on stdin, never in its environment — so it must
        /// carry synthetic test material and never a real credential.
        ///
        /// It exists because a headless CI session cannot unlock the login
        /// keychain: `secrets.write` fails with `errSecInteractionNotAllowed`
        /// before any assertion is reached, which left the helper programs
        /// unprovable in the only lane that runs them (bc#7015).
        case testEnvironmentSecrets([String: String])
    }

    /// Environment variable Harn's `env` secret provider reads one account from.
    static func secretEnvironmentKey(for account: String) -> String {
        let normalized = account.uppercased().map { character in
            character.isASCII && (character.isLetter || character.isNumber) ? character : "_"
        }
        return "HARN_SECRET_\(String(normalized))"
    }

    /// Variables the caller may set that this helper must see.
    ///
    /// The helper runs under `--environment-policy isolated`, and this
    /// allowlist is the whole of what crosses that boundary. `HOME` and the
    /// locale keys are what the runtime itself needs. The rest are the
    /// session-discovery and credential-precedence inputs: a host that resolved its
    /// credential from a dotenv path has to be able to tell the helper where
    /// that path is, or the precedence contract stops at this process.
    private static let inheritedHelperKeys = [
        "HOME", "PATH", "TMPDIR", "LANG", "LC_ALL", "USER", "LOGNAME",
        "BURIN_EVAL_ENV_FILE", "BURIN_EVAL_DOTENV_PATH",
        "DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR", "DISPLAY", "WAYLAND_DISPLAY"
    ]

    /// The provider chain a caller asked for, when it named one this broker can
    /// actually serve.
    ///
    /// The chain used to be overwritten unconditionally, so
    /// `HARN_SECRET_PROVIDERS` in the caller's environment was a silent no-op:
    /// an operator following the documented escape got a byte-identical failure
    /// and no indication that the variable had been discarded. An override that
    /// cannot be observed is worse than one that does not exist.
    ///
    /// A helper cannot serve `env`. Harn's `env` provider writes into the
    /// process that performs the write, and the helpers stage in one process
    /// and verify the read-back in a second one, so the value cannot outlive
    /// the staging process. An explicit `env` chain therefore never reaches a
    /// helper: the broker grants it into `HarnSessionSecretMemory` instead.
    /// This refusal is what a helper run under `env` reports if one is ever
    /// launched anyway.
    static func requestedProviderChain(
        in environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard let raw = environment["HARN_SECRET_PROVIDERS"] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, unsupportedProviderChain(trimmed) == nil else { return nil }
        return trimmed
    }

    /// The refusal to hand back before launching a helper, or `nil` when the
    /// chain this launch would use is one the broker can serve.
    ///
    /// Every durable backend checks the caller's requested chain. The
    /// test-only environment-secrets backend chooses `env` on purpose and
    /// supplies the values to the same process that reads them.
    static func chainRefusal(
        for backend: CredentialHelperBackend,
        in environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CredentialHelperResult? {
        if case .testEnvironmentSecrets = backend { return nil }
        if case .disabled = backend { return .failed(reason: "secret storage is disabled") }
        guard let raw = environment["HARN_SECRET_PROVIDERS"],
              let refusal = unsupportedProviderChain(raw)
        else { return nil }
        return .failed(reason: refusal)
    }

    /// Validate the requested chain before preparing its private storage.
    private static func prepareBackend(
        _ backend: CredentialHelperBackend,
        inheritedEnvironment: [String: String]
    ) -> CredentialHelperResult? {
        if let refusal = chainRefusal(for: backend, in: inheritedEnvironment) { return refusal }
        if case .file(let path) = backend {
            do {
                try SecureDirectory.ensure(at: (path as NSString).deletingLastPathComponent)
            } catch {
                return .failed(reason: "the private secret directory could not be prepared")
            }
        }
        return nil
    }

    /// Why this broker cannot serve `chain`, or `nil` when it can.
    ///
    /// One owner for the question, so the refusal a caller reads and the chain
    /// the helper is handed are decided by the same predicate.
    static func unsupportedProviderChain(_ chain: String) -> String? {
        let providers = chain
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        if providers.contains("file"), providers.contains(where: { $0 != "file" && $0 != "env" }) {
            return "HARN_SECRET_PROVIDERS mixes `file` with another durable backend. "
                + "Choose `file` or `keyring` so grant, verification, and revocation use one store."
        }
        guard providers.contains("env") else { return nil }
        return "HARN_SECRET_PROVIDERS names `env`, which this broker cannot serve: the `env` "
            + "provider writes into the process that performs the write, and staging and "
            + "read-back verification run in separate helper processes, so the value would not "
            + "survive to be verified. Use `keyring`, or grant the credential on a host with a "
            + "reachable secret store."
    }

    private static func brokerEnvironment(
        backend: CredentialHelperBackend = .keyring,
        inherited: [String: String]
    ) -> [String: String] {
        var environment = inheritedHelperKeys.reduce(into: [String: String]()) { result, key in
            if let value = inherited[key], !value.isEmpty {
                result[key] = value
            }
        }
        environment["HARN_SECRET_NAMESPACE"] = secretNamespace
        environment["NO_COLOR"] = "1"
        switch backend {
        case .keyring:
            // A caller-named chain wins. The default stays the durable store,
            // which is the only chain that survives this helper exiting: a
            // write through the `env` provider mutates the helper's OWN process
            // environment, and staging and verification are separate processes.
            let requested = requestedProviderChain(in: inherited)
            environment["HARN_SECRET_PROVIDERS"] = requested ?? "keyring"
            if requested == "file" {
                let resolved = HarnSecretStoreResolver.runtimeEnvironment(environment: inherited)
                environment[HarnSecretStoreResolver.runtimeFilePathEnvironmentKey] =
                    resolved[HarnSecretStoreResolver.runtimeFilePathEnvironmentKey]
            }
        case .file(let path):
            environment["HARN_SECRET_PROVIDERS"] = "file"
            environment[HarnSecretStoreResolver.runtimeFilePathEnvironmentKey] = path
        case .disabled:
            environment["HARN_SECRET_PROVIDERS"] = ""
        case .testEnvironmentSecrets(let secrets):
            environment["HARN_SECRET_PROVIDERS"] = "env"
            for (account, value) in secrets {
                environment[secretEnvironmentKey(for: account)] = value
            }
        }
        return environment
    }

    /// Read each staged account back and compare it to the digest the host
    /// expects.
    ///
    /// `entries()` yields `{key, value}`. Destructuring `{key, digest}` here
    /// bound `digest` to null rather than failing, so the comparison was
    /// vacuously true, the program always threw, and every raw provider
    /// credential was dropped at staging even though the keyring held it and
    /// read back fine (bc#6989).
    ///
    /// The null guard is what keeps that class dead. Without it an expected
    /// digest that never arrived is indistinguishable from a value that does
    /// not match, which is the shape that made the defect survive review.
    static let verificationProgram = """
    const expected = json_parse(harness.stdio.read_stdin() ?? "{}")
    for entry in expected.entries() {
      if json_stringify(entry.value) == "null" {
        throw "provider credential staging verification received no digest for an account"
      }
      if sha256(harness.secrets.read(entry.key)) != entry.value {
        throw "provider credential staging verification failed: the staged value does not match"
      }
    }
    """

    /// Account → digest map sent to `verificationProgram` on stdin.
    ///
    /// Values travel as JSON over stdin, the same path `stageProgram` already
    /// uses. Embedding them in generated Harn source is how a JSON-only
    /// `\/` escape became a Harn lookup of `ns\/key` (bc#6651 / #6664).
    static func verificationExpectedDigests(for credentials: [String: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: credentials.map { account, credential in
            (account, digest(credential))
        })
    }

    private static func digest(_ value: String) -> String {
        digest(Data(value.utf8))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).hexEncodedString()
    }
}

extension HarnProviderCredentialBroker {

    /// What one credential helper run reported.
    ///
    /// The broker used to answer `Bool` here and send the helper's stderr to
    /// `nullDevice`, so a staging fault was mute and had to be reproduced by
    /// hand (bc#6679). `reason` carries the helper's own words instead, already
    /// redacted and reduced to one line, so it is safe to log.
    enum CredentialHelperResult: Sendable, Equatable {
        case succeeded
        case failed(reason: String)

        var succeeded: Bool {
            if case .succeeded = self { return true }
            return false
        }

        /// The redacted diagnostic, or `nil` when the run succeeded.
        var reason: String? {
            if case .failed(let reason) = self { return reason }
            return nil
        }
    }

    /// Longest diagnostic surfaced to a log or a gauntlet report.
    static let maximumDiagnosticCharacters = 800

    /// Strip credential values from helper output and flatten it to one line.
    ///
    /// Observed Harn failures on this path name the account key and the *type*
    /// of an offending argument, and the source frame they print is this file's
    /// compile-time program text, which holds no credential literal — values
    /// travel on stdin. This pass does not depend on that staying true: every
    /// value the invocation handles is removed by substring, in raw and
    /// JSON-escaped form, longest first so a value containing another is not
    /// half-replaced.
    static func redactedDiagnostic(_ raw: String, secrets: [String]) -> String {
        var text = raw
        let material = secrets
            .filter { !$0.isEmpty }
            .flatMap { [$0, jsonEscaped($0)] }
            .sorted { $0.count > $1.count }
        for secret in material where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "<redacted>")
        }
        let flattened = text
            .split(whereSeparator: { $0.isNewline || $0 == "\t" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard flattened.count > maximumDiagnosticCharacters else { return flattened }
        return String(flattened.prefix(maximumDiagnosticCharacters)) + "… (truncated)"
    }

    /// Session indicators are diagnostic context, not proof that a prompt was
    /// displayed or dismissed. A service can also discover its bus by other means.
    static func sessionHasSecretPromptIndicators(
        in environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        #if canImport(Darwin)
        return true
        #else
        let sessionKeys = ["DBUS_SESSION_BUS_ADDRESS", "WAYLAND_DISPLAY", "DISPLAY"]
        return sessionKeys.contains { key in
            !(environment[key]?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
        }
        #endif
    }

    static func diagnosedCause(
        _ diagnostic: String,
        chain: String,
        hasPromptIndicators: Bool = sessionHasSecretPromptIndicators()
    ) -> String {
        let providers = chain
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let tried = providers.isEmpty
            ? "no secret provider was configured"
            : "configured secret providers: \(providers.joined(separator: ", "))"

        let lowered = diagnostic.lowercased()
        let secretServiceFault = lowered.contains("couldn't access platform storage")
            || lowered.contains("prompt dismissed")
            || lowered.contains("ss error")
        guard secretServiceFault, !hasPromptIndicators else {
            return "\(tried); \(diagnostic)"
        }
        return "\(tried); no desktop-session indicators were detected. "
            + "Check whether the session's secret service is reachable. "
            + "The helper reported: \(diagnostic)"
    }

    /// The value as it would appear inside the JSON payload written to stdin,
    /// without the surrounding quotes.
    private static func jsonEscaped(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let encoded = String(data: data, encoding: .utf8),
              encoded.count >= 2 else {
            return value
        }
        return String(encoded.dropFirst().dropLast())
    }
}

/// Drains a helper's stderr while it runs.
///
/// Reading only after exit risks the child blocking on a full pipe buffer,
/// which the deadline would then report as a hang — a diagnostic that
/// manufactures the fault it was added to explain.
private final class HelperOutputCollector: @unchecked Sendable {
    /// Enough for a Harn error with its source frame; a runaway helper cannot
    /// grow the host's memory through this path.
    private static let byteLimit = 16 * 1024

    private let lock = NSLock()
    private var buffer = Data()

    func append(_ chunk: Data) {
        lock.withLock {
            guard buffer.count < Self.byteLimit else { return }
            buffer.append(chunk.prefix(Self.byteLimit - buffer.count))
        }
    }

    /// Redacted, single-line stderr.
    ///
    /// The pipe reader owner joins before diagnostics are read. If that join
    /// remains pending, the caller explicitly reports unmeasured completion.
    ///
    /// Undecodable bytes are reported rather than repaired. Redaction matches
    /// credential values as text, so lossy decoding could leave a value's bytes
    /// in a form no substring rule recognizes.
    func drain(secrets: [String]) -> String {
        let data = lock.withLock { buffer }
        guard let text = String(bytes: data, encoding: .utf8) else {
            return "the helper wrote \(data.count) bytes this host could not decode as UTF-8"
        }
        return HarnProviderCredentialBroker.redactedDiagnostic(text, secrets: secrets)
    }
}
