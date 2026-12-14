//
//  BurinCredentialClient.swift
//  BurinApp
//
//  Credential access for the IDE. The app uses the same cross-platform
//  CredentialService that Harn host capabilities expose to pipelines.
//

import Foundation
import Dispatch
import os.log
import BurinCore

private let credentialBackendLogger = Logger(subsystem: "com.burin.code", category: "BurinCredentialClient")
private let credentialBackendDeadlineSeconds = 1.0
private let didLogCredentialBackendTimeout = MutexBox(initialState: false)

private struct CredentialCacheState: Sendable {
    var values: [String: String] = [:]
    var revisions: [String: UInt64] = [:]
    var mutationGenerations: [String: UInt64] = [:]
    var pendingMutations: [String: Int] = [:]

    mutating func store(_ value: String?, for account: String) {
        revisions[account, default: 0] &+= 1
        storeValue(value, for: account)
    }

    mutating func storeValue(_ value: String?, for account: String) {
        if let value, !value.isEmpty {
            values[account] = value
        } else {
            values.removeValue(forKey: account)
        }
    }

    mutating func beginMutation(for account: String, optimisticValue: String? = nil) -> UInt64 {
        revisions[account, default: 0] &+= 1
        mutationGenerations[account, default: 0] &+= 1
        pendingMutations[account, default: 0] += 1
        if let optimisticValue { storeValue(optimisticValue, for: account) }
        return mutationGenerations[account, default: 0]
    }

    mutating func finishMutation(
        for account: String,
        verifiedValue: String? = nil,
        expectedGeneration: UInt64? = nil
    ) -> Bool {
        let isCurrent = expectedGeneration.map { mutationGenerations[account, default: 0] == $0 } ?? true
        if pendingMutations[account, default: 0] <= 1 {
            pendingMutations.removeValue(forKey: account)
        } else {
            pendingMutations[account, default: 0] -= 1
        }
        revisions[account, default: 0] &+= 1
        if isCurrent, let verifiedValue { storeValue(verifiedValue, for: account) }
        return isCurrent
    }
}

private struct CredentialBackendActivityState: Sendable {
    var activeOperations = 0
    var timedOutOperationActive = false
}

private enum CredentialBackendOutcome<Value: Sendable>: Sendable {
    case completed(Value)
    case timedOut
}

/// Races a blocking backend operation against a caller deadline. The backend
/// work is deliberately not cancelled: Security.framework does not expose a
/// safe cancellation handle for `SecItemCopyMatching`.
private final class CredentialBackendCompletion<Value: Sendable>: @unchecked Sendable {
    private let continuation: MutexBox<CheckedContinuation<CredentialBackendOutcome<Value>, Never>?>

    init(_ continuation: CheckedContinuation<CredentialBackendOutcome<Value>, Never>) {
        self.continuation = MutexBox(initialState: continuation)
    }

    func startIfPending() -> Bool {
        continuation.withLock { $0 != nil }
    }

    @discardableResult
    func finish(_ outcome: CredentialBackendOutcome<Value>) -> Bool {
        let pending = continuation.withLock { current -> CheckedContinuation<CredentialBackendOutcome<Value>, Never>? in
            defer { current = nil }
            return current
        }
        guard let pending else { return false }
        pending.resume(returning: outcome)
        return true
    }
}

@MainActor
protocol BurinCredentialProviding: AnyObject {
    func listAccounts() async -> [String]
    func get(_ account: String) async -> String?
    func set(_ account: String, value: String) async
    func setAndVerify(_ account: String, value: String) async -> Bool
    func delete(_ account: String) async
    func didLastReadTimeOut(for account: String) -> Bool
}

@MainActor
extension BurinCredentialProviding {
    func didLastReadTimeOut(for account: String) -> Bool { false }

    func effectiveValue(
        envKey: String?,
        account: String,
        fallback: [String: String] = [:]
    ) async -> String? {
        if let envKey,
           let hit = CredentialPrecedence.resolve(
               envKeys: [envKey],
               processEnvironment: ProcessInfo.processInfo.environment,
               dotenv: fallback
           ) {
            return hit.value
        }
        if let stored = await get(account), !stored.isEmpty {
            return stored
        }
        return nil
    }
}

protocol BurinCredentialBacking: AnyObject, Sendable {
    func listAccounts() -> [String]
    func get(_ account: String) -> String?
    func set(_ account: String, value: String)
    func delete(_ account: String)
}

extension CredentialService: BurinCredentialBacking {}

@MainActor
final class BurinCredentialClient: BurinCredentialProviding {
    static let shared = BurinCredentialClient()

    private let backend: any BurinCredentialBacking
    private let readBackendQueue = DispatchQueue(label: "com.burin.code.credentials.read")
    private let writeBackendQueue = DispatchQueue(label: "com.burin.code.credentials.write")
    private let cache = MutexBox(initialState: CredentialCacheState())
    private let readBackendActivity = MutexBox(initialState: CredentialBackendActivityState())
    private let timedOutReads = MutexBox(initialState: Set<String>())

    init(backend: any BurinCredentialBacking = CredentialService.shared) {
        self.backend = backend
    }

    func cachedValue(for account: String) -> String? {
        cache.withLock { $0.values[account] }
    }

    func cacheValue(_ value: String?, for account: String) {
        cache.withLock { $0.store(value, for: account) }
    }

    func didLastReadTimeOut(for account: String) -> Bool {
        timedOutReads.withLock { $0.contains(account) }
    }

    func listAccounts() async -> [String] {
        switch await performReadBackend(operation: { $0.listAccounts() }) {
        case .completed(let accounts):
            return accounts.isEmpty ? cache.withLock { $0.values.keys.sorted() } : accounts
        case .timedOut:
            return cache.withLock { $0.values.keys.sorted() }
        }
    }

    func get(_ account: String) async -> String? {
        guard !account.isEmpty else { return nil }
        let revision = cache.withLock { $0.revisions[account, default: 0] }
        let value: String?
        switch await performReadBackend(operation: { $0.get(account) }) {
        case .completed(let storedValue):
            value = storedValue
            timedOutReads.withLock { $0.remove(account) }
        case .timedOut:
            timedOutReads.withLock { $0.insert(account) }
            return cachedValue(for: account)
        }
        return cache.withLock { state in
            guard state.revisions[account, default: 0] == revision,
                  state.pendingMutations[account, default: 0] == 0
            else {
                return state.values[account]
            }
            state.store(value, for: account)
            return value
        }
    }

    func set(_ account: String, value: String) async {
        guard !account.isEmpty else { return }
        guard !value.isEmpty else {
            await delete(account)
            return
        }
        let generation = cache.withLock { $0.beginMutation(for: account, optimisticValue: value) }
        await persistStagedSet(account, value: value, generation: generation)
    }

    /// Stages the cache synchronously for Harn's synchronous host store, then
    /// persists on the serial write queue without waiting on an outstanding read.
    func setInBackground(_ account: String, value: String) {
        guard !account.isEmpty else { return }
        guard !value.isEmpty else {
            deleteInBackground(account)
            return
        }
        let generation = cache.withLock { $0.beginMutation(for: account, optimisticValue: value) }
        Task { @MainActor in
            await persistStagedSet(account, value: value, generation: generation)
        }
    }

    private func persistStagedSet(_ account: String, value: String, generation: UInt64) async {
        _ = await performWriteBackend { $0.set(account, value: value) }
        cache.withLock { $0.finishMutation(for: account, expectedGeneration: generation) }
    }

    /// Persists a credential and reads it back through the durable backend.
    /// Setup flows use this stricter path so an unavailable or denied native
    /// credential store cannot be presented as a successful connection.
    func setAndVerify(_ account: String, value: String) async -> Bool {
        guard !account.isEmpty, !value.isEmpty else { return false }
        let generation = cache.withLock { state in
            state.beginMutation(for: account)
        }
        let persisted: String?
        switch await performWriteBackend(operation: { backend in
            backend.set(account, value: value)
            return backend.get(account)
        }) {
        case .completed(let value):
            persisted = value
        case .timedOut:
            return false
        }
        return cache.withLock { state in
            let isCurrent = state.finishMutation(
                for: account,
                verifiedValue: persisted == value ? persisted : nil,
                expectedGeneration: generation
            )
            return isCurrent && persisted == value
        }
    }

    func delete(_ account: String) async {
        guard !account.isEmpty else { return }
        let generation = cache.withLock { $0.beginMutation(for: account, optimisticValue: "") }
        await persistStagedDelete(account, generation: generation)
    }

    func deleteInBackground(_ account: String) {
        guard !account.isEmpty else { return }
        let generation = cache.withLock { $0.beginMutation(for: account, optimisticValue: "") }
        Task { @MainActor in
            await persistStagedDelete(account, generation: generation)
        }
    }

    private func persistStagedDelete(_ account: String, generation: UInt64) async {
        _ = await performWriteBackend { $0.delete(account) }
        cache.withLock { $0.finishMutation(for: account, expectedGeneration: generation) }
    }

    /// Keychain calls are synchronous and can wait on macOS for access
    /// decisions. Keep that work off the main actor, serializing reads and
    /// writes separately so a stalled read cannot block a mutation locally.
    /// Startup reads use a bounded caller wait. Writes and
    /// write-verification transactions wait for completion so they never
    /// report failure while a timed-out mutation later commits. A timed-out
    /// read remains on the queue because Security.framework does not provide
    /// safe cancellation; queued reads whose callers have timed out are
    /// skipped when they reach the front.
    private func performReadBackend<T: Sendable>(
        operation: @escaping @Sendable (any BurinCredentialBacking) -> T
    ) async -> CredentialBackendOutcome<T> {
        if readBackendActivity.withLock({ $0.timedOutOperationActive }) {
            return .timedOut
        }

        return await performBackend(
            on: readBackendQueue,
            activity: readBackendActivity,
            boundedWait: true,
            operation: operation
        )
    }

    private func performWriteBackend<T: Sendable>(
        operation: @escaping @Sendable (any BurinCredentialBacking) -> T
    ) async -> CredentialBackendOutcome<T> {
        await performBackend(on: writeBackendQueue, operation: operation)
    }

    private func performBackend<T: Sendable>(
        on queue: DispatchQueue,
        activity: MutexBox<CredentialBackendActivityState>? = nil,
        boundedWait: Bool = false,
        operation: @escaping @Sendable (any BurinCredentialBacking) -> T
    ) async -> CredentialBackendOutcome<T> {

        let backend = backend
        return await withCheckedContinuation { continuation in
            let completion = CredentialBackendCompletion(continuation)
            queue.async {
                guard completion.startIfPending() else { return }
                activity?.withLock { $0.activeOperations += 1 }
                let value = operation(backend)
                completion.finish(.completed(value))
                activity?.withLock { state in
                    state.activeOperations -= 1
                    if state.activeOperations == 0 {
                        state.timedOutOperationActive = false
                    }
                }
            }
            if boundedWait {
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + credentialBackendDeadlineSeconds
                ) {
                    // Never nest the completion and activity locks. A backend
                    // can finish at the same time as this deadline callback.
                    activity?.withLock { state in
                        if state.activeOperations > 0 {
                            state.timedOutOperationActive = true
                        }
                    }
                    let didTimeout = completion.finish(.timedOut)
                    guard didTimeout else {
                        activity?.withLock { state in
                            if state.activeOperations == 0 {
                                state.timedOutOperationActive = false
                            }
                        }
                        return
                    }
                    let shouldLog = didLogCredentialBackendTimeout.withLock { didLog in
                        guard !didLog else { return false }
                        didLog = true
                        return true
                    }
                    if shouldLog {
                        credentialBackendLogger.error(
                            "Credential backend exceeded the \(credentialBackendDeadlineSeconds, privacy: .public)-second caller deadline; the Keychain operation was not cancelled"
                        )
                    }
                }
            }
        }
    }
}
