import Foundation
import Dispatch
import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class BurinCredentialClientTests: XCTestCase {
    func testSetGetListAndDeleteUseCredentialServiceBacking() async {
        let backing = InMemoryCredentialBacking()
        let client = BurinCredentialClient(backend: backing)

        await client.set("openai", value: "sk-test")

        let storedValue = await client.get("openai")
        let accounts = await client.listAccounts()
        XCTAssertEqual(storedValue, "sk-test")
        XCTAssertEqual(accounts, ["openai"])

        await client.delete("openai")

        let deletedValue = await client.get("openai")
        let accountsAfterDelete = await client.listAccounts()
        XCTAssertNil(deletedValue)
        XCTAssertEqual(accountsAfterDelete, [])
    }

    func testBackendCallsRunOffMainThread() async {
        let backing = InMemoryCredentialBacking(values: ["openai": "test-token"])
        let client = BurinCredentialClient(backend: backing)

        _ = await client.get("openai")

        XCTAssertTrue(backing.observedOffMainThread)
    }

    func testDelayedBackendTimesOutWhileMainActorProgressesAndCacheWriteWins() async {
        let backing = DelayedCredentialBacking()
        let client = BurinCredentialClient(backend: backing)
        let lookup = Task { await client.get("openai") }
        defer { backing.resumeGet() }

        let backendStarted = await Task.detached { backing.waitUntilGetStarts() }.value
        XCTAssertTrue(backendStarted)
        guard backendStarted else { return }
        let mainActorProgressed = await Task { @MainActor in true }.value
        let backendWasStillWaiting = !backing.hasGetFinished()

        XCTAssertTrue(mainActorProgressed)
        XCTAssertTrue(backendWasStillWaiting)
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let timedOutValue = await lookup.value
        let elapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000_000
        XCTAssertLessThan(elapsedSeconds, 2.0)
        XCTAssertNil(timedOutValue)
        XCTAssertTrue(client.didLastReadTimeOut(for: "openai"))
        XCTAssertFalse(backing.hasGetFinished())
        let queuedReadValue = await client.get("openrouter")
        XCTAssertNil(queuedReadValue)
        XCTAssertFalse(backing.hasGetFinished())

        await client.set("openai", value: "newer-token")
        XCTAssertTrue(backing.hasSetFinished())
        XCTAssertFalse(backing.hasGetFinished())
        backing.resumeGet()
        await Task.detached { backing.waitUntilGetFinishes() }.value
        await client.delete("queue-barrier")
        XCTAssertEqual(backing.getCallCount(), 1)
        XCTAssertEqual(client.cachedValue(for: "openai"), "newer-token")
    }

    func testWriteVerificationWaitsForDelayedWriteAndReturnsSuccess() async {
        let backing = DelayedWriteCredentialBacking()
        let client = BurinCredentialClient(backend: backing)
        let write = Task { await client.setAndVerify("openai", value: "test-token") }
        defer { backing.resumeWrite() }

        let writeStarted = await Task.detached { backing.waitUntilWriteStarts() }.value
        XCTAssertTrue(writeStarted)
        guard writeStarted else { return }
        let mainActorProgressed = await Task { @MainActor in true }.value
        XCTAssertTrue(mainActorProgressed)
        XCTAssertNil(client.cachedValue(for: "openai"))

        backing.resumeWrite()
        let persisted = await write.value
        XCTAssertTrue(persisted)
        XCTAssertEqual(client.cachedValue(for: "openai"), "test-token")
    }

    func testListFallsBackToCachedAccountsWhenBackingCannotList() async {
        let backing = InMemoryCredentialBacking(shouldListAccounts: false)
        let client = BurinCredentialClient(backend: backing)

        await client.set("anthropic", value: "secret")

        let accounts = await client.listAccounts()
        XCTAssertEqual(accounts, ["anthropic"])
    }

    func testEmptySetDeletesStoredValue() async {
        let backing = InMemoryCredentialBacking(values: ["together": "token"])
        let client = BurinCredentialClient(backend: backing)

        await client.set("together", value: "")

        let deletedValue = await client.get("together")
        XCTAssertNil(deletedValue)
        XCTAssertEqual(backing.values, [:])
    }

    func testEffectiveValueUsesFallbackBeforeBacking() async {
        let backing = InMemoryCredentialBacking(values: ["anthropic": "from-keychain"])
        let client = BurinCredentialClient(backend: backing)

        let resolved = await client.effectiveValue(
            envKey: "ANTHROPIC_API_KEY",
            account: "anthropic",
            fallback: ["ANTHROPIC_API_KEY": "from-dotenv"]
        )

        XCTAssertEqual(resolved, "from-dotenv")
        XCTAssertEqual(backing.getCount, 0)
    }

    func testSetAndVerifyDoesNotCacheARejectedWrite() async {
        let backing = InMemoryCredentialBacking(failWrites: true)
        let client = BurinCredentialClient(backend: backing)

        let stored = await client.setAndVerify("duffel/test-access-token", value: "test-token")

        XCTAssertFalse(stored)
        XCTAssertNil(client.cachedValue(for: "duffel/test-access-token"))
    }
}

private final class InMemoryCredentialBacking: BurinCredentialBacking, @unchecked Sendable {
    var values: [String: String]
    private(set) var getCount = 0
    private let shouldListAccounts: Bool
    private let failWrites: Bool
    private(set) var observedOffMainThread = false

    init(
        values: [String: String] = [:],
        shouldListAccounts: Bool = true,
        failWrites: Bool = false
    ) {
        self.values = values
        self.shouldListAccounts = shouldListAccounts
        self.failWrites = failWrites
    }

    func listAccounts() -> [String] {
        observedOffMainThread = !Thread.isMainThread
        return shouldListAccounts ? values.keys.sorted() : []
    }

    func get(_ account: String) -> String? {
        observedOffMainThread = !Thread.isMainThread
        getCount += 1
        return values[account]
    }

    func set(_ account: String, value: String) {
        observedOffMainThread = !Thread.isMainThread
        guard !failWrites else { return }
        values[account] = value
    }

    func delete(_ account: String) {
        observedOffMainThread = !Thread.isMainThread
        values.removeValue(forKey: account)
    }
}

private final class DelayedCredentialBacking: BurinCredentialBacking, @unchecked Sendable {
    private let getStarted = DispatchSemaphore(value: 0)
    private let allowGetToFinish = DispatchSemaphore(value: 0)
    private let getFinished = DispatchSemaphore(value: 0)
    private let setFinished = DispatchSemaphore(value: 0)
    private let getCount = MutexBox(initialState: 0)

    func listAccounts() -> [String] { [] }

    func get(_ account: String) -> String? {
        getCount.withLock { $0 += 1 }
        getStarted.signal()
        _ = allowGetToFinish.wait(timeout: .now() + 3)
        getFinished.signal()
        return "test-token"
    }

    func set(_ account: String, value: String) { setFinished.signal() }
    func delete(_ account: String) {}

    func waitUntilGetStarts() -> Bool {
        getStarted.wait(timeout: .now() + 2) == .success
    }

    func resumeGet() {
        allowGetToFinish.signal()
    }

    func hasGetFinished() -> Bool {
        getFinished.wait(timeout: .now()) == .success
    }

    func waitUntilGetFinishes() {
        getFinished.wait()
    }

    func getCallCount() -> Int {
        getCount.withLock { $0 }
    }

    func hasSetFinished() -> Bool {
        setFinished.wait(timeout: .now()) == .success
    }
}

private final class DelayedWriteCredentialBacking: BurinCredentialBacking, @unchecked Sendable {
    private let writeStarted = DispatchSemaphore(value: 0)
    private let allowWriteToFinish = DispatchSemaphore(value: 0)
    private let values = MutexBox(initialState: [String: String]())

    func listAccounts() -> [String] {
        values.withLock { $0.keys.sorted() }
    }

    func get(_ account: String) -> String? {
        values.withLock { $0[account] }
    }

    func set(_ account: String, value: String) {
        writeStarted.signal()
        _ = allowWriteToFinish.wait(timeout: .now() + 3)
        values.withLock { $0[account] = value }
    }

    func delete(_ account: String) {
        values.withLock { $0.removeValue(forKey: account) }
    }

    func waitUntilWriteStarts() -> Bool {
        writeStarted.wait(timeout: .now() + 2) == .success
    }

    func resumeWrite() {
        allowWriteToFinish.signal()
    }
}
