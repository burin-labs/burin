import Foundation
import XCTest
@testable import BurinCore

final class HarnSessionContinuationTests: XCTestCase {
    func testAnInvalidOptionalReceiptStillRetiresCallbacksAfterAcknowledgedClose() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-invalid-continuation-")
        let vm = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            launchArgumentsPrefix: [files.script.path],
            extraEnvironment: ["BURIN_FAKE_HARN_LOG": files.log.path, "BURIN_FAKE_HARN_CONTINUATION": "malformed"]
        ), keepsRuntimeAlive: true).bridge
        defer { vm.close() }
        try await vm.start(pipelinePath: files.pipeline.path, task: "first", projectRoot: files.directory.path)
        vm.onRequest = { _ in .null }
        vm.onNotification = { _, _ in }
        try await vm.finishSession()
        vm.serialQueue.sync {
            XCTAssertNil(vm.closedSessionContinuation)
            XCTAssertNil(vm.onRequest)
            XCTAssertNil(vm.onNotification)
        }
    }

    func testOnlyTheSameConversationReceivesItsClosedSessionContinuation() async throws {
        let files = try makeFakeHarnFiles(for: self, prefix: "harn-continuation-")
        let vm = HarnAgentTurn(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            launchArgumentsPrefix: [files.script.path],
            extraEnvironment: ["BURIN_FAKE_HARN_LOG": files.log.path, "BURIN_FAKE_HARN_CONTINUATION": "closed-"]
        ), keepsRuntimeAlive: true).bridge
        defer { vm.close() }

        try await vm.start(pipelinePath: files.pipeline.path, task: "first", projectRoot: files.directory.path)
        let first = try XCTUnwrap(vm.sessionId)
        try await vm.finishSession()
        vm.finishTurn()
        try await vm.start(pipelinePath: files.pipeline.path, task: "second", projectRoot: files.directory.path,
                           sessionStart: .resume(first))
        let same = try XCTUnwrap(readJSONRPCRequest(in: files.log, method: "session/load"))
        let params = try XCTUnwrap(same["params"] as? [String: Any])
        XCTAssertEqual(params["sessionId"] as? String, first)
        XCTAssertEqual(params["continuation"] as? String, "closed-" + first)
        try await vm.finishSession()
        vm.finishTurn()

        try await vm.start(pipelinePath: files.pipeline.path, task: "other", projectRoot: files.directory.path,
                           sessionStart: .resume("another-conversation"))
        let requests = try String(contentsOf: files.log, encoding: .utf8).split(separator: "\n")
            .map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .compactMap { $0 }
        let other = try XCTUnwrap(requests.last { $0["method"] as? String == "session/load" })
        let otherParams = try XCTUnwrap(other["params"] as? [String: Any])
        XCTAssertEqual(otherParams["sessionId"] as? String, "another-conversation")
        XCTAssertNil(otherParams["continuation"])
        XCTAssertEqual(requests.filter { $0["method"] as? String == "session/close" }.count, 2)
        vm.close()
        _ = await vm.waitForExit()
        vm.serialQueue.sync { XCTAssertNil(vm.closedSessionContinuation) }
    }
}
