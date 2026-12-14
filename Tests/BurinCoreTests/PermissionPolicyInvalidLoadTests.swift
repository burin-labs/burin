import XCTest

@testable import BurinCore

final class PermissionPolicyInvalidLoadTests: XCTestCase {
    func testPersistedLoadMatchesSharedSwiftRustCorpus() throws {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let data = try Data(
            contentsOf: root.appendingPathComponent(
                "Sources/BurinCore/Resources/permission-policy-parity.fixture.json"
            )
        )
        let corpus = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let cases = try XCTUnwrap(corpus["loadCases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty, "load corpus must exercise the typed seam")

        for testCase in cases {
            let fixture = try makeTempFixture()
            let name = try XCTUnwrap(testCase["name"] as? String)
            if let contents = testCase["contents"] as? String {
                try FileManager.default.createDirectory(
                    atPath: (fixture.userPolicyPath as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true
                )
                try contents.write(
                    toFile: fixture.userPolicyPath,
                    atomically: true,
                    encoding: .utf8
                )
            }
            let store = PermissionPolicyStore(
                projectRoot: fixture.projectRoot,
                userPolicyPath: fixture.userPolicyPath,
                workspaceTrust: .trusted
            )
            switch try XCTUnwrap(testCase["result"] as? String) {
            case "absent":
                guard case .absent(let path) = store.loadPolicy(at: fixture.userPolicyPath) else {
                    return XCTFail("\(name): expected absent")
                }
                XCTAssertEqual(path, fixture.userPolicyPath)
            case "valid":
                guard case .valid(let path, let document) = store.loadPolicy(at: fixture.userPolicyPath) else {
                    return XCTFail("\(name): expected valid")
                }
                XCTAssertEqual(path, fixture.userPolicyPath)
                let normalized = try XCTUnwrap(testCase["normalized"])
                XCTAssertEqual(document, jsonToHarnValue(normalized).asDict, name)
            case "invalid":
                XCTAssertThrowsError(try store.storedRules(layer: .user)) { error in
                    let message = error.localizedDescription
                    XCTAssertTrue(message.contains(fixture.userPolicyPath), "\(name): \(message)")
                    XCTAssertTrue(
                        message.contains(testCase["errorContains"] as? String ?? ""),
                        "\(name): \(message)"
                    )
                }
            default:
                XCTFail("\(name): unknown result")
            }
        }
    }

    func testMalformedPolicyDeniesExecutionAndCannotBeOverwrittenByRemember() throws {
        let fixture = try makeTempFixture()
        try FileManager.default.createDirectory(
            atPath: (fixture.userPolicyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        let malformed = "{"
        try malformed.write(toFile: fixture.userPolicyPath, atomically: true, encoding: .utf8)
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = PermissionApprovalRequest(toolName: "read", rawArguments: [:])

        let effective = store.effectiveApprovalPolicy(mode: .auto)
        let projected = (effective.asDict?["rules"]?.asList ?? []).filter {
            $0.asDict?["source"]?.asString == "burin-invalid-permission-policy"
        }
        XCTAssertEqual(projected.count, 1)
        XCTAssertEqual(projected[0].asDict?["id"]?.asString, "invalid-user-permission-policy")
        XCTAssertEqual(projected[0].asDict?["action"]?.asString, "deny")
        XCTAssertEqual(projected[0].asDict?["match"]?.asDict?["tool"]?.asString, "*")
        let reason = try XCTUnwrap(projected[0].asDict?["reason"]?.asString)
        XCTAssertTrue(reason.contains(fixture.userPolicyPath))
        XCTAssertTrue(reason.contains("invalid JSON"))
        XCTAssertEqual(store.decision(for: request)?.approved, false)
        XCTAssertThrowsError(
            try store.remember(request: request, action: .deny, layer: .user)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains(fixture.userPolicyPath))
            XCTAssertTrue(error.localizedDescription.contains("invalid JSON"))
        }
        XCTAssertEqual(
            try String(contentsOfFile: fixture.userPolicyPath, encoding: .utf8),
            malformed
        )
    }

    func testRememberRefusesUnsupportedExtensionScopeBeforeWriting() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = PermissionApprovalRequest(
            toolName: "extension_command",
            rawArguments: [:],
            policyDecision: [
                "context": .object(["extension_id": .string("harn-latex")])
            ]
        )

        XCTAssertThrowsError(
            try store.remember(request: request, action: .ask, layer: .user)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("extension_id"))
            XCTAssertTrue(error.localizedDescription.contains("continue to ask"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.userPolicyPath))
    }

    private func makeTempFixture() throws -> (projectRoot: String, userPolicyPath: String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-permission-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("workspace"), withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return (
            projectRoot: url.appendingPathComponent("workspace", isDirectory: true).path,
            userPolicyPath: url.appendingPathComponent("home/.burin/permission-policy.json").path
        )
    }
}
