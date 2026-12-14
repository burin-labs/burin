@testable import BurinCore
import Foundation
import XCTest

private struct LogRecord {
    let subsystem: String
    let category: String
    let level: BurinLogLevel
    let message: String
}

final class BurinLoggerSinkTests: XCTestCase {

    func testSinkReceivesEachLevel() {
        final class Captured: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [LogRecord] = []
            func append(_ subsystem: String, _ category: String, _ level: BurinLogLevel, _ message: String) {
                lock.lock()
                storage.append(LogRecord(subsystem: subsystem, category: category, level: level, message: message))
                lock.unlock()
            }
            func snapshot() -> [LogRecord] {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }
        let captured = Captured()
        let token = BurinLogger.registerSink { subsystem, category, level, message in
            captured.append(subsystem, category, level, message)
        }

        let logger = BurinLogger(subsystem: "test.subsystem", category: "test.category")
        logger.debug("debug-msg")
        logger.info("info-msg")
        logger.warning("warn-msg")
        logger.error("error-msg")

        let records = captured.snapshot()
        XCTAssertEqual(records.count, 4)
        XCTAssertEqual(records.map(\.level), [.debug, .info, .warning, .error])
        XCTAssertEqual(records.map(\.message), ["debug-msg", "info-msg", "warn-msg", "error-msg"])
        for record in records {
            XCTAssertEqual(record.subsystem, "test.subsystem")
            XCTAssertEqual(record.category, "test.category")
        }
        token.unregister()
    }

    func testSinkUnregisterStopsDelivery() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func bump() { lock.lock(); count += 1; lock.unlock() }
            func value() -> Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let counter = Counter()
        let token = BurinLogger.registerSink { _, _, _, _ in
            counter.bump()
        }
        let logger = BurinLogger(subsystem: "s", category: "c")
        logger.info("first")
        token.unregister()
        logger.info("second")

        XCTAssertEqual(counter.value(), 1)
    }

    /// The defect this predicate was extracted for. The invalid-wildcard notice
    /// is written on the `permissions` category, and the IDE's sink decided what
    /// to show by testing the name against four words, none of which appear in
    /// it. The warning was logged and the person was never told.
    func testThePermissionsNoticeReachesThePerson() {
        XCTAssertTrue(
            BurinLogger.reachesTheUser(subsystem: "com.burin.code", category: "permissions"),
            "the category that reports an invalid permissions config must be visible"
        )
    }

    /// The negative control, and the reason the predicate is a decision rather
    /// than a formality: a category nobody listed stays silent, so the assertion
    /// above cannot pass by the predicate simply saying yes.
    func testAnUnlistedCategoryStaysSilent() {
        XCTAssertFalse(
            BurinLogger.reachesTheUser(subsystem: "com.burin.code", category: "MetadataManager")
        )
    }

    /// The categories the IDE showed before the predicate moved into BurinCore
    /// still reach the person, so the extraction did not quietly narrow it.
    func testTheCategoriesTheIdeAlreadyShowedStillReach() {
        for category in ["harnpack-trust", "AgentPipelineRunner", "pipeline", "bridge"] {
            XCTAssertTrue(
                BurinLogger.reachesTheUser(subsystem: "com.burin.code", category: category),
                "\(category) was visible before and must stay visible"
            )
        }
    }

    func testMultipleSinksReceiveSameRecord() {
        final class Bucket: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func add(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
            func count() -> Int { lock.lock(); defer { lock.unlock() }; return values.count }
        }
        let bucketA = Bucket()
        let bucketB = Bucket()
        let tokenA = BurinLogger.registerSink { _, _, _, msg in
            bucketA.add(msg)
        }
        let tokenB = BurinLogger.registerSink { _, _, _, msg in
            bucketB.add(msg)
        }
        BurinLogger(subsystem: "x", category: "y").info("payload")

        XCTAssertEqual(bucketA.count(), 1)
        XCTAssertEqual(bucketB.count(), 1)
        tokenA.unregister()
        tokenB.unregister()
    }
}
