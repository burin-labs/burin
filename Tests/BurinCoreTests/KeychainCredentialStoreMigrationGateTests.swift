#if canImport(Security)

import XCTest
@testable import BurinCore

/// Regression coverage for the once-only legacy-migration gate in
/// `KeychainCredentialStore`. The store flips `didMigrate` and then copies
/// legacy → canonical keychain entries; the gate must hold its lock for the
/// entire copy so that any thread observing the migration as "done" is
/// guaranteed the canonical service is already populated. The earlier
/// implementation set `didMigrate = true` and released the lock *before*
/// running the copy, so a concurrent reader could pass the gate and read the
/// canonical service while it was still empty — a transient "credential
/// missing" on first launch after a legacy upgrade. These tests pin the gate
/// ordering without touching the real Keychain by driving the gate with an
/// instrumented body.
final class KeychainCredentialStoreMigrationGateTests: XCTestCase {

    /// Shared, lock-guarded observations recorded by the instrumented body
    /// and by each thread once it returns from the gate.
    private struct Observations {
        var bodyRunCount = 0
        var bodyInFlight = false
        var bodyFinished = false
        /// True if any thread returned from the gate before the body had
        /// finished its work — the exact defect the fix closes.
        var sawIncompleteWork = false
    }

    func testGateRunsBodyExactlyOnceUnderConcurrency() {
        // `KeychainCredentialStore` is a lock-guarded `final class` that is
        // thread-safe by construction but is not declared `Sendable`. Hand the
        // single shared instance to the worker threads through a `MutexBox`
        // (the project's Sendable lock primitive) so the `@Sendable` thread
        // closures can pull the reference out without an unchecked capture.
        let sharedStore = MutexBox(initialState: KeychainCredentialStore(service: "com.burin.test.gate"))
        let observations = MutexBox(initialState: Observations())

        let body: @Sendable () -> Void = {
            observations.withLock { $0.bodyInFlight = true }
            // Give concurrent callers a real window to (incorrectly) slip past
            // the gate while the work is mid-flight.
            Thread.sleep(forTimeInterval: 0.05)
            observations.withLock {
                $0.bodyRunCount += 1
                $0.bodyFinished = true
                $0.bodyInFlight = false
            }
        }

        let threadCount = 16
        let started = DispatchSemaphore(value: 0)
        let go = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)

        for _ in 0..<threadCount {
            Thread.detachNewThread {
                started.signal()
                go.wait()
                let store = sharedStore.withLock { $0 }
                store.runMigrationOnce(body)
                // The instant this call returns, the migration must be fully
                // complete. If the body is still in flight (or never ran), the
                // gate let us through too early.
                observations.withLock { obs in
                    if obs.bodyInFlight || !obs.bodyFinished {
                        obs.sawIncompleteWork = true
                    }
                }
                done.signal()
            }
        }

        for _ in 0..<threadCount { started.wait() }
        for _ in 0..<threadCount { go.signal() }
        for _ in 0..<threadCount { done.wait() }

        let result = observations.withLock { $0 }
        XCTAssertEqual(result.bodyRunCount, 1, "Migration body must run exactly once across all threads")
        XCTAssertTrue(result.bodyFinished, "Migration body must have completed")
        XCTAssertFalse(
            result.sawIncompleteWork,
            "A thread returned from the gate before migration finished — the canonical service could read empty"
        )
    }

    func testGateSkipsBodyAfterFirstRun() {
        let store = KeychainCredentialStore(service: "com.burin.test.gate.skip")
        let runCount = MutexBox(initialState: 0)
        let body: () -> Void = { runCount.withLock { $0 += 1 } }

        store.runMigrationOnce(body)
        store.runMigrationOnce(body)
        store.runMigrationOnce(body)

        XCTAssertEqual(runCount.withLock { $0 }, 1, "Subsequent gate calls must not re-run the migration body")
    }

    func testConcreteStoreIsInertInDefaultXCTestProcess() {
        let processInfo = ProcessInfo.processInfo
        let originalName = processInfo.processName
        let markerKeys = [
            "XCTestConfigurationFilePath", "XCTestBundlePath",
            SystemCredentialAccessPolicy.skipEnvironmentKey,
            SystemCredentialAccessPolicy.testOptInEnvironmentKey
        ]
        let originalMarkers = markerKeys.map { processInfo.environment[$0] }
        defer {
            processInfo.processName = originalName
            for (key, value) in zip(markerKeys, originalMarkers) {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        processInfo.processName = "burin"
        for key in markerKeys { unsetenv(key) }

        // Refuse to run the concrete backend if the policy regresses: the
        // negative control must fail an assertion, never ask for a real secret.
        guard SystemCredentialAccessPolicy.isXCTestRuntimeLoaded,
              SystemCredentialAccessPolicy.isDisabled() else {
            XCTFail("A renamed XCTest runner without environment markers must remain isolated")
            return
        }
        let store = KeychainCredentialStore(service: "com.burin.test.system-access")

        store.set("prompt-canary", value: "must-not-reach-keychain")

        XCTAssertNil(store.get("prompt-canary"))
        XCTAssertEqual(store.listAccounts(), [])
        store.delete("prompt-canary")
    }
}

#endif
