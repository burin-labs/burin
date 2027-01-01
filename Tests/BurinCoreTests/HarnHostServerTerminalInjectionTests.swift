//
//  HarnHostServerTerminalInjectionTests.swift
//  BurinCoreTests
//
//  Security regression for the `terminal/create` command-injection finding:
//  the ACP `command` + `args[]` argv array used to be space-joined into a
//  single `sh -c` string, so a shell metacharacter (`; | $() \``) in any
//  `args` element executed a second command. `handleTerminalCreate` now runs
//  in argv mode when `args` is present, passing `args` directly as the process
//  argument vector with no shell, so metacharacters are inert literals.
//

import XCTest
@testable import BurinCore

final class HarnHostServerTerminalInjectionTests: XCTestCase {
    private func makeServer(projectRoot: String, trusted: Bool = true) -> HarnHostServer {
        WorkspaceTrustStore.shared.setTrustLevel(trusted ? .trusted : .untrusted, forProjectRoot: projectRoot)
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        return HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)
    }

    /// A metacharacter in an `args` element must be passed as a literal
    /// argument, not interpreted by a shell. We pass `args` that — under the
    /// old space-join-into-`sh -c` behavior — would have run a second command
    /// to create a sentinel file. With argv-mode spawning, the file is never
    /// created.
    func testTerminalCreateDoesNotShellInterpretArgs() async throws {
        let projectRoot = NSTemporaryDirectory() + "burin-terminject-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: projectRoot, withIntermediateDirectories: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }

        let sentinel = projectRoot + "/pwned-\(UUID().uuidString)"
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sentinel),
            "precondition: sentinel must not exist yet"
        )

        let server = makeServer(projectRoot: projectRoot)
        // `echo` with an injection payload as a single argv element. Under the
        // old `sh -c "echo ; touch <sentinel>"` join this created the sentinel.
        let payload = "; touch \(sentinel)"
        let createResult = server.handleTerminalCreate(params: .object([
            "command": .string("echo"),
            "args": .array([.string("safe"), .string(payload)]),
            "cwd": .string(projectRoot)
        ]))

        guard let termId = createResult.objectValue?["terminalId"]?.stringValue else {
            XCTFail("terminal/create failed: \(createResult)")
            return
        }

        let waitResult = await server.handleTerminalWaitForExit(
            params: .object(["terminalId": .string(termId), "timeout": .int(10)])
        )

        // The payload must have been echoed verbatim (argv mode), not split by
        // a shell into a second command.
        let stdout = waitResult.objectValue?["stdout"]?.stringValue ?? ""
        XCTAssertTrue(
            stdout.contains(payload),
            "argv element should be echoed literally, got stdout: \(stdout)"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sentinel),
            "metacharacter in args was shell-interpreted and created \(sentinel)"
        )
    }

    func testTerminalWaitsUntilTheFolderIsTrusted() async throws {
        let projectRoot = NSTemporaryDirectory() + "burin-termtrust-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        let marker = projectRoot + "/ran"
        let server = makeServer(projectRoot: projectRoot)
        let params: ACPValue = .object([
            "command": .string("touch"), "args": .array([.string(marker)]), "cwd": .string(projectRoot)
        ])

        WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: projectRoot)
        let refused = server.handleTerminalCreate(params: params)
        XCTAssertNil(refused.objectValue?["terminalId"])
        XCTAssertEqual(refused.objectValue?["error"]?.stringValue, FolderNotTrusted().errorDescription)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: projectRoot)
        let started = server.handleTerminalCreate(params: params)
        let terminalID = try XCTUnwrap(started.objectValue?["terminalId"]?.stringValue)
        _ = await server.handleTerminalWaitForExit(
            params: .object(["terminalId": .string(terminalID), "timeout": .int(10)])
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
    }

    /// The assistant names the folder a workflow runs for, so the session's own
    /// folder must be trusted as well.
    func testWorkflowsAskAboutTheSessionsFolderToo() async throws {
        let scratch = try ScratchSpace()
        let sessionRoot = scratch.root.path + "-session"
        addTeardownBlock { scratch.cleanup() }
        WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: sessionRoot)
        let handlers = makeServer(projectRoot: sessionRoot, trusted: false).workflowHostHandlers()
        for method in ["inspect_bundle", "inspect_proposal", "run_bundle", "shadow", "patch"] {
            let handler = try XCTUnwrap(handlers[method], method)
            let answer = try await handler(.object(["project_root": .string(scratch.root.path)]))
            XCTAssertEqual(
                answer.objectValue?["error"]?.stringValue, FolderNotTrusted().errorDescription, method
            )
        }
    }

    /// argv mode runs the named command directly with its argument vector.
    func testTerminalCreateArgvModeRunsCommandLiterally() async throws {
        let projectRoot = NSTemporaryDirectory() + "burin-terminject-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: projectRoot, withIntermediateDirectories: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }

        let server = makeServer(projectRoot: projectRoot)
        let createResult = server.handleTerminalCreate(params: .object([
            "command": .string("echo"),
            "args": .array([.string("hello"), .string("world")]),
            "cwd": .string(projectRoot)
        ]))
        guard let termId = createResult.objectValue?["terminalId"]?.stringValue else {
            XCTFail("terminal/create failed: \(createResult)")
            return
        }
        let waitResult = await server.handleTerminalWaitForExit(
            params: .object(["terminalId": .string(termId), "timeout": .int(10)])
        )
        let stdout = (waitResult.objectValue?["stdout"]?.stringValue ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        XCTAssertEqual(stdout, "hello world")
    }
}
