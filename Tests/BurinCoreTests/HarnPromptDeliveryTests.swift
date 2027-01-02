import Foundation
import XCTest
@testable import BurinCore

final class HarnPromptDeliveryTests: XCTestCase {
    func testTightenedPrivacyBlocksTheFirstPromptBeforeTheWatcherRuns() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "privacy-before-prompt-")
        let path = files.directory.appendingPathComponent("config.json").path
        try PrivacyProfile.update(path: path) { $0.inferenceReach = .anyHosted }
        let vm = makeHarnTestBridge(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            timeoutSeconds: 30, launchArgumentsPrefix: [files.script.path],
            extraEnvironment: ["BURIN_FAKE_HARN_LOG": files.log.path],
            privacyProfilePath: path
        ))
        defer { vm.close() }
        do {
            try await vm.start(
                pipelinePath: files.pipeline.path, task: "first", projectRoot: files.directory.path,
                onSessionReady: { _ in
                    do {
                        try PrivacyProfile.update(path: path) { $0.inferenceReach = .localOnly }
                    } catch {
                        XCTFail("could not save privacy settings")
                    }
                }
            )
            XCTFail("the first prompt ran under the old limit")
        } catch HarnVMError.cancelled {}
        let records = try readFakeHarnLog(in: files.log)
        XCTAssertTrue(records.contains { $0["method"] as? String == "session/new" })
        XCTAssertFalse(records.contains { $0["method"] as? String == "session/prompt" })
    }

    func testInsertionRequiresMatchingNonemptyReceiptBeforeAdoptingDeliveryTurn() async throws {
        for mode in ["missing", "empty", "whitespace", "mismatched", "valid"] {
            let files = try makeFakeHarnFiles(for: self, prefix: "delivery-receipt-\(mode)-")
            let vm = makeHarnTestBridge(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
                timeoutSeconds: 30, launchArgumentsPrefix: [files.script.path],
                extraEnvironment: [
                    "BURIN_FAKE_HARN_LOG": files.log.path,
                    "BURIN_FAKE_HARN_DELIVERY_RECEIPT": mode
                ]
            ))
            defer { vm.close() }
            try await vm.start(pipelinePath: files.pipeline.path, task: "root", projectRoot: files.directory.path)
            XCTAssertFalse(vm.isPromptRequestPending)
            do {
                let outcome = try await vm.deliverUserMessage("queued", delivery: .queue, messageId: "expected-id")
                XCTAssertEqual(mode, "valid", "a turn result is not an insertion receipt")
                XCTAssertEqual(outcome, .inserted(messageId: "expected-id"))
            } catch DecodingError.dataCorrupted {
                XCTAssertNotEqual(mode, "valid")
            }
            let request = try await deliveryPromptRequest(in: files.log)
            XCTAssertEqual((request["params"] as? [String: Any])?["messageId"] as? String, "expected-id")
            XCTAssertEqual(vm.serialQueue.sync { vm.deliveredTurnRunning }, mode == "valid")
            XCTAssertFalse(vm.withdrawPendingPrompt(messageId: "expected-id"))
            vm.close()
            _ = await vm.waitForExit(timeout: 5)
        }
    }

    func testTurnEndingBeforeInsertionSettlesWithoutIdleUpdate() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "delivery-terminal-")
        let vm = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            timeoutSeconds: 30, launchArgumentsPrefix: [files.script.path],
            extraEnvironment: [
                "BURIN_FAKE_HARN_LOG": files.log.path,
                "BURIN_FAKE_HARN_RUN_DELIVERY_TURN": "1",
                "BURIN_FAKE_HARN_DELIVERY_RECEIPT": "terminal_before_insertion"
            ]
        ), keepsRuntimeAlive: true).bridge
        defer { vm.close() }
        try await vm.start(pipelinePath: files.pipeline.path, task: "root", projectRoot: files.directory.path)
        XCTAssertEqual(vm.promptResult?._meta?.harn.terminal?.kind, .natural)
        do {
            _ = try await vm.deliverUserMessage("not inserted", delivery: .queue, messageId: "opener")
            XCTFail("a terminal result must not fabricate an insertion receipt")
        } catch DecodingError.dataCorrupted {}
        let settled = expectation(description: "terminal opener settled without idle")
        let waiter = Task { await vm.awaitDeliveredTurns(); settled.fulfill() }
        await fulfillment(of: [settled], timeout: 3)
        waiter.cancel()
        XCTAssertFalse(vm.serialQueue.sync { vm.deliveredTurnRunning })
        XCTAssertEqual(vm.promptResult?._meta?.harn.terminal?.kind, .userCancelled)
        XCTAssertTrue(vm.isReusable)
        vm.close()
        _ = await vm.waitForExit(timeout: 5)
    }

    func testRetainedDeliveryTurnStopWithdrawsPendingBeforeCancelAndReusesVM() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "delivery-stop-")
        let vm = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            timeoutSeconds: 30, launchArgumentsPrefix: [files.script.path],
            extraEnvironment: [
                "BURIN_FAKE_HARN_LOG": files.log.path,
                "BURIN_FAKE_HARN_RUN_DELIVERY_TURN": "1",
                "BURIN_FAKE_HARN_SECOND_PROMPT_DELAY": "4"
            ]
        ), keepsRuntimeAlive: true).bridge
        defer { vm.close() }
        try await vm.start(pipelinePath: files.pipeline.path, task: "root", projectRoot: files.directory.path)
        let inserted = try await vm.deliverUserMessage("follow up", delivery: .queue, messageId: "follow-up")
        XCTAssertEqual(inserted, .inserted(messageId: "follow-up"))
        XCTAssertFalse(vm.isPromptRequestPending, "the original request has already settled")
        XCTAssertTrue(vm.serialQueue.sync { vm.deliveredTurnRunning })

        let dispatched = expectation(description: "second delivery written")
        let pending = Task { try await vm.deliverUserMessage(
            "withdraw this", delivery: .queue, messageId: "pending",
            onDispatched: { dispatched.fulfill() }
        ) }
        await fulfillment(of: [dispatched], timeout: 3)
        vm.cancel()
        let withdrawn = try await pending.value
        XCTAssertEqual(withdrawn, .withdrawn(reason: "request_cancelled"))
        let stopped = expectation(description: "delivery turn settled")
        let settlement = Task { await vm.awaitDeliveredTurns(); stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 3)
        settlement.cancel()
        XCTAssertTrue(vm.isReusable)
        let late = try await vm.deliverUserMessage("too late", messageId: "late")
        XCTAssertEqual(late, .unavailable)
        let records = try readFakeHarnLog(in: files.log)
        XCTAssertFalse(records.contains { ($0["params"] as? [String: Any])?["messageId"] as? String == "late" })
        let withdrawal = try XCTUnwrap(records.firstIndex { $0["method"] as? String == "$/cancel_request" })
        let cancel = try XCTUnwrap(records.firstIndex { $0["method"] as? String == "session/cancel" })
        XCTAssertLessThan(withdrawal, cancel)

        vm.finishTurn()
        try await vm.start(pipelinePath: files.pipeline.path, task: "next", projectRoot: files.directory.path)
        XCTAssertTrue(vm.isReusable, "old cancellation escalation cannot kill the following slow turn")
        XCTAssertEqual(try readFakeHarnLog(in: files.log).filter { $0["method"] as? String == "initialize" }.count, 1)
        vm.close()
        _ = await vm.waitForExit(timeout: 5)
    }
}
