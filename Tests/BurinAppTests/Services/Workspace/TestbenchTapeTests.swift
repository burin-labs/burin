//
//  TestbenchTapeTests.swift
//  BurinAppTests
//

import XCTest
@testable import BurinApp
import BurinCore

final class TestbenchTapeTests: XCTestCase {
    func testPayloadRenderingRedactsSecretsAndHiddenReasoning() throws {
        let response: [String: HarnValue] = [
            "thinking": .string("private chain of thought"),
            "api_key": .string("sk-test-secret"),
            "message": .string("github token ghs_abcdefghijklmnopqrstuvwxyzABCDEFGHIJ"),
            "aws": .string("AKIAABCDEFGHIJKLMNOP"),
            "branch": .string("sk-feature-branch")
        ]

        let rendered = TestbenchPayloadRedactor.prettyJSON(TestbenchPayloadRedactor.redact(["response": .dict(response)]))

        XCTAssertTrue(rendered.contains("[hidden]"))
        XCTAssertTrue(rendered.contains("[redacted]"))
        XCTAssertFalse(rendered.contains("private chain of thought"))
        XCTAssertFalse(rendered.contains("sk-test-secret"))
        XCTAssertFalse(rendered.contains("ghs_abcdefghijklmnopqrstuvwxyzABCDEFGHIJ"))
        XCTAssertFalse(rendered.contains("AKIAABCDEFGHIJKLMNOP"))
        XCTAssertTrue(rendered.contains("sk-feature-branch"))
    }

    func testPayloadRenderingRedactsAuthorizationAndEscapedNewlineSecrets() {
        let payload: [String: HarnValue] = [
            "headers": .string("Authorization: Bearer provider-secret-key"),
            "log": .string(#"FIREWORKS_API_KEY=fireworks-escaped-secret\nx-api-key: provider-secret-key"#),
            "safe": .string("Set FIREWORKS_API_KEY in your environment")
        ]

        let rendered = TestbenchPayloadRedactor.prettyJSON(TestbenchPayloadRedactor.redact(payload))

        XCTAssertTrue(rendered.contains("Authorization: Bearer [redacted]"))
        XCTAssertTrue(rendered.contains(#"FIREWORKS_API_KEY=[redacted]\\nx-api-key: [redacted]"#))
        XCTAssertTrue(rendered.contains("Set FIREWORKS_API_KEY in your environment"))
        XCTAssertFalse(rendered.contains("fireworks-escaped-secret"))
        XCTAssertFalse(rendered.contains("provider-secret-key"))
    }

    func testPayloadRenderingStructurallyExcludesProtectedProfileValues() {
        let sentinel = "profile-value-must-never-reach-a-tape"
        let payload: [String: HarnValue] = [
            "protected_values": .dict([
                "legal_identity": .dict(["given_name": .string(sentinel)]),
                "travel_documents": .list([.dict(["number": .string(sentinel)])])
            ]),
            "metadata": .dict([
                "field_classes": .list([.string("legal_identity"), .string("travel_documents")])
            ])
        ]

        let rendered = TestbenchPayloadRedactor.prettyJSON(TestbenchPayloadRedactor.redact(payload))

        XCTAssertFalse(rendered.contains(sentinel))
        XCTAssertTrue(rendered.contains("[redacted]"))
        XCTAssertTrue(rendered.contains("legal_identity"))
        XCTAssertTrue(rendered.contains("travel_documents"))
    }

    func testDiscoveryFindsTapeBinAndTapeFiles() throws {
        let root = try makeScratchRoot()
        let runs = root.appendingPathComponent(".harn-runs/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
        for name in ["run.tape", "tape.bin", "notes.txt"] { try Data().write(to: runs.appendingPathComponent(name)) }

        let summaries = TestbenchTapeDiscovery.discover(projectRoot: root.path)

        XCTAssertEqual(Set(summaries.map(\.displayName)), ["run.tape", "tape.bin"])
        XCTAssertTrue(summaries.allSatisfy { $0.runID == "demo" })
    }

    private func makeScratchRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-testbench-tape-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
