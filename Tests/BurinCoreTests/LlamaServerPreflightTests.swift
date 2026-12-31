import XCTest
@testable import BurinCore

final class LlamaServerPreflightTests: XCTestCase {

    func testParseModelIdsFromOpenAICompatPayload() {
        let payload = Data("""
        {
          "object": "list",
          "data": [
            { "id": "qwen3.6", "object": "model" },
            { "id": "another-model", "object": "model" }
          ]
        }
        """.utf8)
        let ids = LlamaServerPreflight.parseModelIds(from: payload)
        XCTAssertEqual(ids, ["qwen3.6", "another-model"])
    }

    func testParseModelIdsFromModelsArrayFallback() {
        let payload = Data("""
        {
          "models": [
            { "name": "qwen3.6" },
            { "id": "gguf-alias" }
          ]
        }
        """.utf8)
        let ids = LlamaServerPreflight.parseModelIds(from: payload)
        XCTAssertEqual(ids, ["qwen3.6", "gguf-alias"])
    }

    func testParseModelIdsFromEmptyPayload() {
        XCTAssertTrue(LlamaServerPreflight.parseModelIds(from: Data("{}".utf8)).isEmpty)
        XCTAssertTrue(LlamaServerPreflight.parseModelIds(from: Data("not json".utf8)).isEmpty)
    }

    func testShouldAutoStartDefaultsOff() {
        // Unset → OFF, the same default the Rust surface asserts in
        // `local_llama_server::tests::auto_start_is_opt_in`. Spawning a
        // process is something the user starts, not something a turn does
        // silently (bc#6475).
        XCTAssertFalse(LlamaServerPreflight.shouldAutoStart(environment: [:]))
        XCTAssertFalse(
            LlamaServerPreflight.shouldAutoStart(
                environment: ["BURIN_AUTO_START_LLAMACPP": "garbage"]
            ),
            "Unrecognized values keep the default OFF"
        )
    }

    func testShouldAutoStartHonorsOptOut() {
        for value in ["0", "false", "no", "off", ""] {
            XCTAssertFalse(
                LlamaServerPreflight.shouldAutoStart(
                    environment: ["BURIN_AUTO_START_LLAMACPP": value]
                ),
                "Expected '\(value)' to opt out of auto-start"
            )
        }
        for value in ["1", "true", "yes", "on"] {
            XCTAssertTrue(
                LlamaServerPreflight.shouldAutoStart(
                    environment: ["BURIN_AUTO_START_LLAMACPP": value]
                )
            )
        }
    }

    func testDefaultsMatchLauncherContract() {
        XCTAssertEqual(LlamaServerPreflight.defaultBaseURL, "http://127.0.0.1:8001")
        XCTAssertEqual(LlamaServerPreflight.autoStartEnvVar, "BURIN_AUTO_START_LLAMACPP")
        XCTAssertEqual(
            LlamaServerPreflight.launcherScriptRelativePath,
            "scripts/local-llama-qwen36.sh"
        )
    }

    func testTheProjectsServerScriptWaitsForTrust() throws {
        let root = NSTemporaryDirectory() + "llama-script-\(UUID().uuidString)"
        let script = root + "/" + LlamaServerPreflight.launcherScriptRelativePath
        defer {
            WorkspaceTrustStore.shared.forget(projectRoot: root)
            try? FileManager.default.removeItem(atPath: root)
        }
        try FileManager.default.createDirectory(
            atPath: (script as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try "#!/bin/sh\n: > ran\n".write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)

        XCTAssertNotNil(LlamaServerPreflight.launchServer(repoRoot: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/ran"))
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
        XCTAssertNil(LlamaServerPreflight.launchServer(repoRoot: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/ran"))
    }
}
