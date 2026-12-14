import Combine
import XCTest
@testable import BurinApp
@testable import BurinCore

/// `PassthroughSubject.send` is thread-safe but the type predates `Sendable`,
/// so hand it across a dispatch boundary through an explicit box rather than
/// weakening the test file's concurrency checking.
private final class SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Regression cover for bc#6608: the menu-bar status item crashed inside
/// `SerialExecutor.isMainExecutor` because a main-actor-isolated closure was
/// stored as Combine's plain `(Input) -> Void` and invoked from whatever
/// context the scheduler delivered on.
final class MainActorDeliveryTests: XCTestCase {

    /// The precondition the crash needed: a bare `sink` runs its handler on the
    /// sending thread. Nothing about writing the closure inside main-actor code
    /// changes that — the isolation is erased at the call boundary, which is
    /// why the old shape depended on a dynamic executor check at every value.
    ///
    /// This is the "before" half of the fix. It is deliberately asserted with a
    /// non-isolated recording closure: the isolated version of this same
    /// delivery is what faults, and a fault cannot be asserted in-process
    /// without taking the whole test run down with it.
    func testBareSinkRunsTheHandlerOnTheSendingThread() {
        let subject = PassthroughSubject<Int, Never>()
        let sender = SendableBox(subject)
        let delivered = expectation(description: "value delivered")
        let wasOnMainThread = MutexBox<Bool>(initialState: true)

        let cancellable = subject.sink { _ in
            wasOnMainThread.withLock { $0 = Thread.isMainThread }
            delivered.fulfill()
        }
        defer { cancellable.cancel() }

        DispatchQueue.global().async { sender.value.send(1) }
        wait(for: [delivered], timeout: 5)

        XCTAssertFalse(
            wasOnMainThread.withLock { $0 },
            "A bare sink delivers on the sending thread, so a main-actor closure here is unowned."
        )
    }

    /// The "after" half: `sinkOnMainActor` puts the handler on the main actor
    /// by construction, whatever thread the upstream sends from.
    func testSinkOnMainActorDeliversOnTheMainActorFromABackgroundSend() {
        let subject = PassthroughSubject<Int, Never>()
        let sender = SendableBox(subject)
        let delivered = expectation(description: "value delivered")
        let observed = MutexBox<Bool>(initialState: false)
        let received = MutexBox<Int>(initialState: 0)

        let cancellable = subject.sinkOnMainActor { value in
            MainActor.assertIsolated()
            observed.withLock { $0 = Thread.isMainThread }
            received.withLock { $0 = value }
            delivered.fulfill()
        }
        defer { cancellable.cancel() }

        DispatchQueue.global().async { sender.value.send(7) }
        wait(for: [delivered], timeout: 5)

        XCTAssertTrue(observed.withLock { $0 })
        XCTAssertEqual(received.withLock { $0 }, 7)
    }

    /// Many sends from several threads at once must all land on the main actor
    /// and none may be lost — the failure storm that preceded the crash
    /// delivered repeatedly while the main thread was busy.
    func testEveryValueFromConcurrentSendersLandsOnTheMainActor() {
        let subject = PassthroughSubject<Int, Never>()
        let sender = SendableBox(subject)
        let sendCount = 200
        let delivered = expectation(description: "all values delivered")
        delivered.expectedFulfillmentCount = sendCount
        let offMainDeliveries = MutexBox<Int>(initialState: 0)

        let cancellable = subject.sinkOnMainActor { _ in
            if !Thread.isMainThread {
                offMainDeliveries.withLock { $0 += 1 }
            }
            delivered.fulfill()
        }
        defer { cancellable.cancel() }

        DispatchQueue.concurrentPerform(iterations: sendCount) { index in
            sender.value.send(index)
        }
        wait(for: [delivered], timeout: 20)

        XCTAssertEqual(offMainDeliveries.withLock { $0 }, 0)
    }

    /// Cancelling must stop delivery even when a send races the cancel, so a
    /// torn-down observer never reaches a handler that captured it.
    func testCancelledSubscriptionStopsDelivering() {
        let subject = PassthroughSubject<Int, Never>()
        let firstDelivered = expectation(description: "first value delivered")
        let deliveries = MutexBox<Int>(initialState: 0)

        let cancellable = subject.sinkOnMainActor { _ in
            deliveries.withLock { $0 += 1 }
            firstDelivered.fulfill()
        }

        subject.send(1)
        wait(for: [firstDelivered], timeout: 5)

        cancellable.cancel()
        subject.send(2)
        subject.send(3)

        // Drain any main-actor work the cancelled subscription might have
        // queued before observing the final count.
        let drained = expectation(description: "main actor drained")
        Task { @MainActor in drained.fulfill() }
        wait(for: [drained], timeout: 5)

        XCTAssertEqual(deliveries.withLock { $0 }, 1)
    }
}
