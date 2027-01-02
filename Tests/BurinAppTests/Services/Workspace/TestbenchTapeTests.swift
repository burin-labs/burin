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
        // Runs recorded into the project by an earlier version stay there and are not listed.
        for (runs, names) in [
            (TestbenchTapeDiscovery.folder(projectRoot: root.path).appendingPathComponent("demo"), ["run.tape", "tape.bin", "notes.txt"]),
            (root.appendingPathComponent(".harn-runs/old"), ["run.tape"])
        ] {
            try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
            for name in names { try Data().write(to: runs.appendingPathComponent(name)) }
        }

        let summaries = TestbenchTapeDiscovery.discover(projectRoot: root.path)

        XCTAssertEqual(Set(summaries.map(\.displayName)), ["run.tape", "tape.bin"])
        XCTAssertTrue(summaries.allSatisfy { $0.runID == "demo" })
    }

    /// Each folder path has its own runs: a worktree, or another project of the
    /// same name. A link to a project shows the runs of the project.
    func testRunsAreKeptOutsideTheProjectPerFolder() throws {
        let root = try makeScratchRoot()
        let (project, other) = (root.appendingPathComponent("a/app"), root.appendingPathComponent("b/app"))
        for folder in [project, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: project)

        let recorded = StudioRunProcess.directory(projectRoot: project.path, prefix: "run")
        try FileManager.default.createDirectory(at: recorded, withIntermediateDirectories: true)
        try Data().write(to: recorded.appendingPathComponent("run.tape"))

        let runs = TestbenchTapeDiscovery.folder(projectRoot: project.path)
        XCTAssertEqual(recorded.deletingLastPathComponent().path, runs.path)
        XCTAssertTrue(runs.path.hasPrefix(BurinPlatformPaths.burinDirectory + "/studio/runs/app-"), runs.path)
        for folder in [runs, runs.deletingLastPathComponent()] {
            let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o700, folder.path)
        }
        XCTAssertEqual(TestbenchTapeDiscovery.discover(projectRoot: project.path).map(\.runID), [recorded.lastPathComponent])
        XCTAssertEqual(TestbenchTapeDiscovery.discover(projectRoot: link.path).map(\.runID), [recorded.lastPathComponent])
        XCTAssertEqual(TestbenchTapeDiscovery.discover(projectRoot: other.path), [])
    }

    private func makeScratchRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-testbench-tape-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
