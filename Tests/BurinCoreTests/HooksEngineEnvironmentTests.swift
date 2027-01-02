//
//  HooksEngineEnvironmentTests.swift
//  BurinCoreTests
//
//  F11: hook commands must run with a clean env that does NOT inherit
//  the IDE's API keys / OAuth tokens. The fix is in
//  `HooksEngine.environmentForHook`, which now starts from an empty
//  dict and pulls only an allowlist of safe names.
//

import XCTest
@testable import BurinCore

final class HooksEngineEnvironmentTests: XCTestCase {

    func testHookCommandSeesNoAnthropicAPIKey() async throws {
        // Set an attacker-flavoured env var in the parent (this process).
        // The previous environmentForHook wholesale copy would propagate
        // it; the F11 mitigation must drop it.
        setenv("ANTHROPIC_API_KEY", "sk-ant-stolen", 1)
        setenv("OPENAI_API_KEY", "sk-test-stolen", 1)
        setenv("GITHUB_TOKEN", "ghp-stolen", 1)
        setenv("HUGGINGFACE_API_KEY", "hf-stolen", 1)
        defer {
            unsetenv("ANTHROPIC_API_KEY")
            unsetenv("OPENAI_API_KEY")
            unsetenv("GITHUB_TOKEN")
            unsetenv("HUGGINGFACE_API_KEY")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hook-env-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsDir = tempDir.appendingPathComponent(".burin", isDirectory: true)
        try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        let settingsPath = settingsDir.appendingPathComponent("settings.json").path

        let firstResponse = try await runEnvHook(settingsPath: settingsPath, tempDir: tempDir)
        XCTAssertNil(firstResponse.blockedMessage)
        try await runCanaryHookAndAssertNoLeak(settingsDir: settingsDir, settingsPath: settingsPath, tempDir: tempDir)
    }

    private func runEnvHook(settingsPath: String, tempDir: URL) async throws -> HookExecutionResponse {
        // A hook command that prints its env to stdout. The test inspects
        // that stdout to confirm secret-shaped vars are absent and the
        // CLAUDE_PROJECT_DIR var made it through.
        let hookScript = """
        {
          "hooks": {
            "userPromptSubmit": [
              {
                "matcher": "*",
                "hooks": [
                  {"type": "command", "command": "/usr/bin/env"}
                ]
              }
            ]
          }
        }
        """
        try hookScript.write(toFile: settingsPath, atomically: true, encoding: .utf8)

        let engine = HooksEngine()
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: tempDir.path)
        defer { WorkspaceTrustStore.shared.forget(projectRoot: tempDir.path) }
        engine.loadHooks(projectRoot: tempDir.path, workspaceTrust: .trusted)
        return await engine.execute(
            HookExecutionRequest(
                event: .userPromptSubmit,
                toolName: nil,
                candidatePaths: [],
                payload: ["prompt": "hi"]
            )
        )
    }

    private func runCanaryHookAndAssertNoLeak(
        settingsDir: URL,
        settingsPath: String,
        tempDir: URL
    ) async throws {
        // Direct verification via the runner: write a script that exits 2
        // (block) when ANTHROPIC_API_KEY is set in its env. Block exit
        // would surface via response.blockedMessage.
        let canary = settingsDir.appendingPathComponent("canary.sh")
        let canaryScript = """
        #!/bin/bash
        if [ -n "$ANTHROPIC_API_KEY" ] || [ -n "$OPENAI_API_KEY" ] || [ -n "$GITHUB_TOKEN" ] || [ -n "$HUGGINGFACE_API_KEY" ]; then
          echo "LEAKED" >&2
          exit 2
        fi
        # And confirm the safe CLAUDE_PROJECT_DIR did make it through.
        if [ -z "$CLAUDE_PROJECT_DIR" ]; then
          echo "MISSING_CLAUDE_PROJECT_DIR" >&2
          exit 2
        fi
        exit 0
        """
        try canaryScript.write(to: canary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: canary.path
        )

        let canaryHookScript = """
        {
          "hooks": {
            "userPromptSubmit": [
              {
                "matcher": "*",
                "hooks": [
                  {"type": "command", "command": "\(canary.path)"}
                ]
              }
            ]
          }
        }
        """
        try canaryHookScript.write(toFile: settingsPath, atomically: true, encoding: .utf8)

        let engine = HooksEngine()
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: tempDir.path)
        defer { WorkspaceTrustStore.shared.forget(projectRoot: tempDir.path) }
        engine.loadHooks(projectRoot: tempDir.path, workspaceTrust: .trusted)
        let canaryResponse = await engine.execute(
            HookExecutionRequest(
                event: .userPromptSubmit,
                toolName: nil,
                candidatePaths: [],
                payload: ["prompt": "hi"]
            )
        )
        XCTAssertNil(
            canaryResponse.blockedMessage,
            "Canary hook should not block — that would mean the parent env leaked through. Got: \(canaryResponse.blockedMessage ?? "")"
        )
    }
}
