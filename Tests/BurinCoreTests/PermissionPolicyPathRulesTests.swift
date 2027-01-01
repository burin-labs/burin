//
//  PermissionPolicyPathRulesTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class PermissionPolicyPathRulesTests: XCTestCase {
    private func store(rules: String) throws -> PermissionPolicyStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("path-rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for name in ["plan.txt", "open.txt"] {
            try "text\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("link.txt").path, withDestinationPath: "plan.txt"
        )
        let policy = root.appendingPathComponent("policy.json")
        try "{\"rules\": [\(rules)]}".write(to: policy, atomically: true, encoding: .utf8)
        return PermissionPolicyStore(
            projectRoot: root.path, userPolicyPath: policy.path, workspaceTrust: .trusted
        )
    }

    func testAnAuthoredRuleKeepsItsFileAndLinksToItBack() throws {
        let paths: Set = ["plan.txt", "link.txt", "open.txt"]
        for action in ["deny", "ask"] {
            let rule = "{\"id\": \"plan\", \"action\": \"\(action)\", \"match\": {\"path\": \"**/plan*\"}}"
            XCTAssertEqual(try store(rules: rule).filesKeptBack(among: paths), ["plan.txt", "link.txt"], action)
        }
        XCTAssertEqual(try store(rules: "").filesKeptBack(among: paths), [])
    }

    func testABackgroundPipelineReceivesTheRules() throws {
        let rule = "{\"id\": \"plan\", \"action\": \"deny\", \"match\": {\"path\": \"**/plan*\"}}"
        let input = try store(rules: rule).addingPathRules(to: .dict(["task": .string("x")])).asDict
        XCTAssertEqual(input?["task"]?.asString, "x")
        let ids = input?["approval_policy"]?.asDict?["rules"]?.asList?.compactMap { $0.asDict?["id"]?.asString }
        XCTAssertTrue(ids?.contains("plan") == true)
    }

    func testAScanQuotesNothingFromAKeptBackFile() throws {
        func folder(_ path: String) -> FolderRecord {
            var folder = FolderRecord(id: path, relativePath: path)
            folder.context.importExamples = ["import \(path)"]
            return folder
        }
        func file(_ path: String) -> FileRecord {
            FileRecord(id: path, relativePath: path, fileName: path, language: "Swift")
        }
        func symbol(_ path: String) -> SymbolRecord {
            SymbolRecord(id: path, name: path, kind: .function, filePath: path, line: 1, signature: path)
        }
        let paths = ["kept/plan.swift", "open/main.swift"]
        var scan = ScanResult(
            project: ProjectMetadata(), folders: [folder("kept"), folder("open")], files: paths.map(file),
            symbols: paths.map(symbol), dependencies: [], repoMap: "signatures"
        )
        let rule = "{\"id\": \"plan\", \"action\": \"deny\", \"match\": {\"path\": \"**/plan*\"}}"

        scan.leaveOutKeptBackText(rules: try store(rules: rule))

        XCTAssertEqual(scan.symbols.map(\.filePath), ["open/main.swift"])
        XCTAssertEqual(scan.folders.map(\.context.importExamples), [[], ["import open"]])
        XCTAssertEqual(scan.repoMap, "")
        XCTAssertEqual(scan.files.count, 2, "the names stay")
    }
}
