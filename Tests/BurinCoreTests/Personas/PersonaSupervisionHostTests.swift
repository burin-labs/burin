import XCTest
@testable import BurinCore

private struct PersonaRunnerInvocation {
    let manifestPath: String
    let stateDirectory: String
    let arguments: [String]
}

private struct PersonaRunnerResponse {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

final class PersonaSupervisionHostTests: XCTestCase {
    private var tempProject: URL!

    override func setUpWithError() throws {
        tempProject = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-persona-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempProject, withIntermediateDirectories: true)

        let personaDir = tempProject.appendingPathComponent(".burin/personas/scout", isDirectory: true)
        try FileManager.default.createDirectory(at: personaDir, withIntermediateDirectories: true)
        try """
        [package]
        name = "burin-test-personas"
        version = "0.1.0"

        [[personas]]
        name = "scout"
        version = "0.1.0"
        description = "test"
        entry_workflow = "manifest.harn#run"
        autonomy_tier = "shadow"
        receipt_policy = "optional"
        capabilities = ["workspace.read_text"]
        """
        .write(to: personaDir.appendingPathComponent("harn.toml"), atomically: true, encoding: .utf8)

        let triggerDir = personaDir.appendingPathComponent("fixtures/triggers", isDirectory: true)
        try FileManager.default.createDirectory(at: triggerDir, withIntermediateDirectories: true)
        try """
        {
          "provider": "github",
          "kind": "pull_request",
          "metadata": { "pr_number": "42", "repo": "burin-labs/harn" },
          "estimated_cost_usd": 0.05,
          "estimated_tokens": 1200
        }
        """
        .write(to: triggerDir.appendingPathComponent("opened.json"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        if let tempProject {
            try? FileManager.default.removeItem(at: tempProject)
        }
    }

    func testListGoesThroughHarnViaInjectedRunner() throws {
        let scripted = ScriptedRunner(responses: [
            PersonaRunnerResponse(exitCode: 0, stdout: "[{\"name\": \"scout\", \"autonomy_tier\": \"shadow\"}]", stderr: "")
        ])
        let host = makeHost(runner: scripted.runner)

        let listed = try unwrap(host.list(projectRoot: tempProject.path))
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed.first?["name"] as? String, "scout")

        XCTAssertEqual(scripted.invocations.count, 1)
        let argv = scripted.invocations[0].arguments
        XCTAssertEqual(argv.first, "list")
        XCTAssertTrue(argv.contains("--json"))
        XCTAssertTrue(scripted.invocations[0].manifestPath
            .hasSuffix(".burin/personas/scout/harn.toml"))
        XCTAssertTrue(scripted.invocations[0].stateDirectory
            .hasSuffix(".burin/personas/state"))
    }

    func testRunFixtureSendsTriggerFollowedByStatus() throws {
        let scripted = ScriptedRunner(responses: [
            PersonaRunnerResponse(exitCode: 0, stdout: "{\"status\": \"completed\", \"persona\": \"scout\", \"run_id\": \"deterministic\"}", stderr: ""),
            PersonaRunnerResponse(exitCode: 0, stdout: "{\"name\": \"scout\", \"state\": \"idle\", \"value_receipts\": []}", stderr: "")
        ])
        let host = makeHost(runner: scripted.runner)

        let result = try unwrap(host.runFixture(
            personaName: "scout",
            fixture: "opened",
            projectRoot: tempProject.path,
            at: Date(timeIntervalSince1970: 1_793_000_000)
        ))

        XCTAssertEqual(result.persona, "scout")
        XCTAssertEqual(result.fixture, "opened")
        XCTAssertEqual(result.fixturePayload.provider, "github")
        XCTAssertEqual(result.fixturePayload.kind, "pull_request")
        XCTAssertEqual(result.fixturePayload.metadata["pr_number"], "42")
        XCTAssertEqual(result.triggerReceipt["run_id"] as? String, "deterministic")
        XCTAssertEqual(result.status["state"] as? String, "idle")

        XCTAssertEqual(scripted.invocations.count, 2)
        let triggerArgv = scripted.invocations[0].arguments
        XCTAssertEqual(triggerArgv.first, "trigger")
        XCTAssertTrue(triggerArgv.contains("scout"))
        XCTAssertTrue(triggerArgv.contains("--provider"))
        XCTAssertTrue(triggerArgv.contains("github"))
        XCTAssertTrue(triggerArgv.contains("--kind"))
        XCTAssertTrue(triggerArgv.contains("pull_request"))
        XCTAssertTrue(triggerArgv.contains("--metadata"))
        XCTAssertTrue(triggerArgv.contains("pr_number=42"))
        XCTAssertTrue(triggerArgv.contains("--at"))
        XCTAssertEqual(scripted.invocations[1].arguments.first, "status")
    }

    func testFixtureNotFoundProducesActionableError() throws {
        let host = makeHost(runner: ScriptedRunner(responses: [] as [PersonaRunnerResponse]).runner)
        switch host.runFixture(personaName: "scout", fixture: "ghost", projectRoot: tempProject.path) {
        case .success:
            XCTFail("expected fixture lookup to fail")
        case .failure(let error):
            guard case .fixtureNotFound(let detail) = error else {
                return XCTFail("expected fixtureNotFound, got \(error)")
            }
            XCTAssertTrue(detail.contains("ghost"))
        }
    }

    func testProjectPersonaManifestsRequireWorkspaceTrust() {
        let untrusted = PersonaManifestDiscovery.manifestCandidatePaths(
            projectRoot: tempProject.path,
            environment: [:],
            fileManager: .default,
            workspaceTrust: .untrusted
        )
        XCTAssertFalse(untrusted.contains { $0.hasPrefix(tempProject.path) })

        let trusted = PersonaManifestDiscovery.manifestCandidatePaths(
            projectRoot: tempProject.path,
            environment: [:],
            fileManager: .default,
            workspaceTrust: .trusted
        )
        XCTAssertTrue(trusted.contains { $0.hasSuffix(".burin/personas/scout/harn.toml") })
    }

    func testHarnInvocationFailureSurfacesExitCodeAndOutput() throws {
        let scripted = ScriptedRunner(responses: [PersonaRunnerResponse(exitCode: 1, stdout: "", stderr: "no manifest registered persona")])
        let host = makeHost(runner: scripted.runner)
        switch host.list(projectRoot: tempProject.path) {
        case .success:
            XCTFail("expected harn invocation to fail")
        case .failure(let error):
            guard case .harnInvocationFailed(let exitCode, let output) = error else {
                return XCTFail("expected harnInvocationFailed, got \(error)")
            }
            XCTAssertEqual(exitCode, 1)
            XCTAssertTrue(output.contains("no manifest"))
        }
    }

    // MARK: - helpers

    private final class ScriptedRunner: @unchecked Sendable {
        private let lock = NSLock()
        private var responses: [PersonaHarnInvocationResult]
        private(set) var invocations: [PersonaRunnerInvocation] = []

        init(responses: [PersonaRunnerResponse]) {
            self.responses = responses.map {
                PersonaHarnInvocationResult(exitCode: $0.exitCode, stdout: $0.stdout, stderr: $0.stderr)
            }
        }

        var runner: PersonaSupervisionHost.HarnRunner {
            { [self] _, manifestPath, stateDirectory, arguments, _ in
                self.lock.lock()
                self.invocations.append(PersonaRunnerInvocation(
                    manifestPath: manifestPath,
                    stateDirectory: stateDirectory,
                    arguments: arguments
                ))
                let response: PersonaHarnInvocationResult = self.responses.isEmpty
                    ? PersonaHarnInvocationResult(exitCode: 0, stdout: "{}", stderr: "")
                    : self.responses.removeFirst()
                self.lock.unlock()
                return response
            }
        }
    }

    private func makeHost(runner: @escaping PersonaSupervisionHost.HarnRunner) -> PersonaSupervisionHost {
        let manifestPath = tempProject
            .appendingPathComponent(".burin/personas/scout/harn.toml").path
        // Pin the discovery surface to the synthetic manifest so the tests
        // never see stray harn.toml files in the developer's `~/projects`.
        let env: [String: String] = ["BURIN_HARN_PERSONA_MANIFESTS": manifestPath]
        return PersonaSupervisionHost(
            environment: { env },
            binaryResolver: { "/usr/bin/true" },
            runner: runner
        )
    }

    private func unwrap<T>(_ result: Result<T, PersonaSupervisionError>, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        switch result {
        case .success(let value): return value
        case .failure(let error):
            XCTFail("unexpected failure: \(error)", file: file, line: line)
            throw error
        }
    }
}
