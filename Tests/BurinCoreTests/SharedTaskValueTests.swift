import XCTest
@testable import BurinCore

final class SharedTaskValueTests: XCTestCase {
    func testProducerValueAndFailureReachTheWaiter() async throws {
        let value = try await sharedTaskValue(of: Task { 17 })
        XCTAssertEqual(value, 17)
        enum Failure: Error, Equatable { case expected }
        do {
            _ = try await sharedTaskValue(of: Task<Int, Error> { throw Failure.expected })
            XCTFail("producer failure was accepted as a value")
        } catch {
            XCTAssertEqual(error as? Failure, .expected)
        }
    }

    func testCancelledWaiterSettlesWhileTheSharedProducerIsStillHeld() async throws {
        let held = AsyncStream<Int>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let producer = Task {
            started.continuation.yield(())
            var iterator = held.stream.makeAsyncIterator()
            return await iterator.next()
        }
        var observed = started.stream.makeAsyncIterator()
        let start: Void? = await observed.next()
        XCTAssertNotNil(start)
        let cancelled = expectation(description: "caller cancellation settles before producer release")
        let waiter = Task {
            do {
                return try await sharedTaskValue(of: producer)
            } catch {
                if error is CancellationError { cancelled.fulfill() }
                throw error
            }
        }
        waiter.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertFalse(producer.isCancelled, "another caller still owns the shared result")
        held.continuation.yield(23)
        held.continuation.finish()
        do {
            _ = try await waiter.value
            XCTFail("a cancelled waiter retained the pending producer")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let value = try await sharedTaskValue(of: producer)
        XCTAssertEqual(value, 23, "late completion remains usable and must not resume the cancelled waiter twice")
        started.continuation.finish()
    }
}
