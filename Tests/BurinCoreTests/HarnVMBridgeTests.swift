//
//  HarnVMBridgeTests.swift
//  BurinCoreTests
//
//  Tests for the Harn VM ACP bridge: value conversion, host server
//  dispatch, binary discovery, integration with real harn binary.
//

// This consolidated bridge-test suite predates the 1000-line SwiftLint file
// length threshold; splitting it is tracked separately. Disable the file-size
// rule so the canonical-permission (#2639) edits stay focused.
// swiftlint:disable file_length

import XCTest
import CollaborationEngine
@testable import BurinCore

// MARK: - HarnValue ↔ ACPValue Conversion

final class HarnValueRPCTests: XCTestCase {

    func testStringRoundTrip() {
        let original = HarnValue.string("hello")
        XCTAssertEqual(HarnValue.fromACPValue(original.toACPValue()), original)
    }

    func testIntRoundTrip() {
        let original = HarnValue.int(42)
        XCTAssertEqual(HarnValue.fromACPValue(original.toACPValue()), original)
    }

    func testFloatRoundTrip() {
        let original = HarnValue.float(3.14)
        XCTAssertEqual(HarnValue.fromACPValue(original.toACPValue()), original)
    }

    func testBoolRoundTrip() {
        XCTAssertEqual(HarnValue.fromACPValue(HarnValue.bool(true).toACPValue()), .bool(true))
    }

    func testNilRoundTrip() {
        XCTAssertEqual(HarnValue.fromACPValue(HarnValue.nilValue.toACPValue()), .nilValue)
    }

    func testListRoundTrip() {
        let original = HarnValue.list([.string("a"), .int(1)])
        XCTAssertEqual(HarnValue.fromACPValue(original.toACPValue()), original)
    }

    func testDictRoundTrip() {
        let original = HarnValue.dict(["key": .string("value")])
        XCTAssertEqual(HarnValue.fromACPValue(original.toACPValue()), original)
    }
}

// MARK: - ACPValue.doubleValue

final class ACPValueDoubleTests: XCTestCase {
    func testDoubleFromDouble() { XCTAssertEqual(ACPValue.double(3.14).doubleValue, 3.14) }
    func testDoubleFromInt() { XCTAssertEqual(ACPValue.int(42).doubleValue, 42.0) }
    func testDoubleFromString() { XCTAssertNil(ACPValue.string("x").doubleValue) }
    func testDoubleFromNull() { XCTAssertNil(ACPValue.null.doubleValue) }
}

// MARK: - HarnHostServer ACP Dispatch

// swiftlint:disable:next type_body_length
final class HarnHostServerTests: XCTestCase {
    private let permissionOptions: ACPValue = .array([
        .object([
            "optionId": .string("opaque-allow-once"),
            "name": .string("Allow once"),
            "kind": .string("allow_once")
        ]),
        .object([
            "optionId": .string("opaque-reject"),
            "name": .string("Reject"),
            "kind": .string("reject_once")
        ])
    ])

    /// A grant echoes the opaque ID of the offered `allow_once` option.
    private func assertGranted(_ result: ACPValue, _ message: String = "") {
        XCTAssertEqual(result["outcome"]?["outcome"]?.stringValue, "selected", message)
        XCTAssertEqual(result["outcome"]?["optionId"]?.stringValue, "opaque-allow-once", message)
    }

    /// A denial echoes the opaque ID of the offered `reject` option.
    private func assertRejected(_ result: ACPValue, _ message: String = "") {
        XCTAssertEqual(result["outcome"]?["outcome"]?.stringValue, "selected", message)
        XCTAssertEqual(result["outcome"]?["optionId"]?.stringValue, "opaque-reject", message)
    }

    // swiftlint:disable:next large_tuple
    private func makeServer() -> (HarnHostServer, CapturingVMDelegate, HarnPipelineBridge) {
        let projectRoot = NSTemporaryDirectory() + "harn-host-server-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = CapturingVMDelegate()
        let config = makePipelineConfig()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test", config: config)
        let callbacks = HostCallbackRegistry()
        callbacks.register("test_callback") { _ in .string("You are a test assistant") }
        ctx.hostCallbacks = callbacks
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        return (HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge), del, bridge)
    }

    private func processShellInvocation(_ server: HarnHostServer, _ params: [String: ACPValue]) async throws -> ACPValue {
        let request = ACPRequest(id: 14, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("process.shell_invocation"),
                .object(params)
            ])
        ]))
        return try await server.handleRequest(request)
    }

    func testBuiltinCallHostCall() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 1, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([.string("test_callback"), .object([:])])
        ]))
        let result = try await server.handleRequest(request)
        XCTAssertEqual(result.stringValue, "You are a test assistant")
    }

    func testBuiltinCallHostCapabilities() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 11, method: "builtin_call", params: .object([
            "name": .string("host_capabilities"),
            "args": .array([])
        ]))
        let result = try await server.handleRequest(request)
        XCTAssertTrue(result["workspace"]?.arrayValue?.contains(.string("append_jsonl")) ?? false)
        XCTAssertTrue(result["workspace"]?.arrayValue?.contains(.string("invalidate_caches")) ?? false)
        XCTAssertNil(result["ast"])
        XCTAssertNil(result["text"])
        XCTAssertTrue(result["project"]?.arrayValue?.contains(.string("metadata_get")) ?? false)
        XCTAssertTrue(result["project"]?.arrayValue?.contains(.string("metadata_inspect")) ?? false)
        XCTAssertFalse(result["project"]?.arrayValue?.contains(.string("topology")) ?? false)
        XCTAssertTrue(result["project"]?.arrayValue?.contains(.string("intake_status")) ?? false)
        XCTAssertTrue(result["secret"]?.arrayValue?.contains(.string("get")) ?? false)
        XCTAssertTrue(result["secret"]?.arrayValue?.contains(.string("set")) ?? false)
        XCTAssertTrue(result["secret"]?.arrayValue?.contains(.string("delete")) ?? false)
        XCTAssertTrue(result["secret"]?.arrayValue?.contains(.string("list")) ?? false)
        XCTAssertTrue(result["runtime"]?.arrayValue?.contains(.string("pipeline_input")) ?? false)
        XCTAssertTrue(result["runtime"]?.arrayValue?.contains(.string("set_result")) ?? false)
        // web_search/web_fetch moved into lib/tools/web.harn; the `web.*`
        // host capability was retired with them.
        XCTAssertNil(result["web"])
        // #411: `runtime.approved_plan` was retired with the plan-and-execute
        // pipeline. The approved plan now lives inside the unified-loop
        // transcript (the prior `emit_plan` tool call), not as a separate
        // host-side string the executor pipeline asks for at run time.
        XCTAssertFalse(result["runtime"]?.arrayValue?.contains(.string("approved_plan")) ?? true)
        XCTAssertFalse(result["workspace"]?.arrayValue?.contains(.string("apply_edit")) ?? true)
        XCTAssertFalse(result["project"]?.arrayValue?.contains(.string("scope_test_command")) ?? true)
    }

    func testMissingDeclaredHostCapabilitiesIsEmptyForBuiltInRuntimeSurface() {
        let (server, _, _) = makeServer()
        XCTAssertEqual(server.missingDeclaredHostCapabilities(), [])
    }

    func testRegisteredRuntimeCallbacksStillAppearInRuntimeCapabilities() async throws {
        let (server, _, _) = makeServer()
        server.context.hostCallbacks?.register("host.runtime.set_result") { _ in .bool(true) }
        server.context.hostCallbacks?.register("host.runtime.pipeline_input") { _ in .dict([:]) }

        XCTAssertEqual(server.missingDeclaredHostCapabilities(), [])

        let capabilities = try await server.handleRequest(
            ACPRequest(id: 111, method: "builtin_call", params: .object([
                "name": .string("host_capabilities"),
                "args": .array([])
            ]))
        )
        XCTAssertTrue(capabilities["runtime"]?.arrayValue?.contains(.string("pipeline_input")) ?? false)
        XCTAssertTrue(capabilities["runtime"]?.arrayValue?.contains(.string("set_result")) ?? false)
    }

    func testAgentEventRoutesWorkspaceAnchorChange() {
        let (server, _, _) = makeServer()
        let captured = MutexBox<HarnWorkspaceAnchorChange?>(initialState: nil)
        server.onWorkspaceAnchorChanged = { change in
            captured.withLock { $0 = change }
        }

        server.handleNotification(method: HarnProtocolConstants.harnAgentEventMethod, params: .object([
            "kind": .string("anchor_changed"),
            "sessionId": .string("session-1"),
            "previous": .null,
            "current": .object([
                "primary": .string("/tmp/reanchored"),
                "additional_roots": .array([
                    .object([
                        "path": .string("/tmp/reanchored-lib"),
                        "mount_mode": .string("extend")
                    ])
                ])
            ]),
            "carryTranscript": .bool(false),
            "compacted": .bool(false),
            "reason": .null
        ]))

        let change = captured.withLock { $0 }
        XCTAssertEqual(change?.sessionId, "session-1")
        XCTAssertEqual(change?.current.primary, "/tmp/reanchored")
        XCTAssertEqual(change?.current.additionalRoots.first?.path, "/tmp/reanchored-lib")
    }

    func testBuiltinCallHostHasDoesNotAdvertiseRetiredRuntimeTaskAndDryRun() async throws {
        let (server, _, _) = makeServer()
        for op in ["task", "dry_run"] {
            let request = ACPRequest(id: 12, method: "builtin_call", params: .object([
                "name": .string("host_has"),
                "args": .array([.string("runtime"), .string(op)])
            ]))
            let result = try await server.handleRequest(request)
            XCTAssertEqual(result, .bool(false), "runtime.\(op)")
        }
    }

    func testPipelineInputCarriesTask() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 13, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([.string("runtime.pipeline_input"), .object([:])])
        ]))
        let result = try await server.handleRequest(request)
        XCTAssertEqual(result["task"]?.stringValue, "test")
        XCTAssertEqual(result["dry_run"]?.boolValue, false)
        XCTAssertEqual(result["web_tools_enabled"]?.boolValue, false)
    }

    func testBuiltinCallHostCallProjectIntakeStatusReturnsSnapshot() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 14, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([.string("project.intake_status"), .object([:])])
        ]))
        let result = try await server.handleRequest(request)
        XCTAssertEqual(result["has_scan_result"]?.boolValue, false)
        XCTAssertEqual(result["metadata_ready_state"]?.stringValue, "unknown")
        XCTAssertEqual(result["ready"]?.boolValue, false)
    }

    func testBuiltinCallHostCallProjectMetadataInspectReturnsOriginAndFreshness() async throws {
        let (server, _, _) = makeServer()
        let testsDir = (server.context.projectRoot as NSString).appendingPathComponent("tests/unit")
        try FileManager.default.createDirectory(atPath: testsDir, withIntermediateDirectories: true)
        try "fixture".write(
            toFile: (testsDir as NSString).appendingPathComponent("conftest.py"),
            atomically: true,
            encoding: .utf8
        )

        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.set(MetadataNamespace.test, "framework", .string("pytest"))
        store.entries["."] = root

        var tests = DirectoryMetadata()
        tests.set(MetadataNamespace.test, "setupFiles", .list([.string("tests/conftest.py")]))
        store.entries["tests"] = tests

        var unit = DirectoryMetadata()
        unit.set(MetadataNamespace.test, "setupFileContents", .string("def session():"))
        store.entries["tests/unit"] = unit

        server.context.directoryMetadata = store

        let request = ACPRequest(id: 16, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("project.metadata_inspect"),
                .object([
                    "dir": .string("tests/unit/api"),
                    "namespace": .string("test"),
                    "key": .string("setupFileContents")
                ])
            ])
        ]))
        let folder = server.context.projectRoot
        WorkspaceTrustStore.shared.forget(projectRoot: folder)
        let held = try await server.handleRequest(request)
        XCTAssertNil(held["resolved"]?.objectValue?["setupFileContents"], "saved notes wait for trust")

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: folder)
        let result = try await server.handleRequest(request)

        XCTAssertEqual(result["origin_dir"]?.stringValue, "tests/unit")
        XCTAssertEqual(result["resolved"]?.objectValue?["setupFileContents"]?.stringValue, "def session():")
        XCTAssertEqual(result["origin"]?.objectValue?["setupFileContents"]?.stringValue, "def session():")
        XCTAssertEqual(result["stale_tier1"]?.boolValue, false)
        XCTAssertEqual(result["stale_tier2"]?.boolValue, false)
    }

    func testBuiltinCallHostCallCodeIndexCapabilityWasRetired() async throws {
        // The `codeindex` host capability moved into harn-hostlib in #403.
        // Pipelines now call `hostlib_code_index_*` builtins directly, so
        // any leftover `host_call("codeindex.…", …)` from a stale pipeline
        // must surface a clear unknown-capability error rather than
        // silently succeeding against a stub.
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 17, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([.string("codeindex.current_agent_id"), .object([:])])
        ]))
        do {
            _ = try await server.handleRequest(request)
            XCTFail("expected hostCapabilityUnavailable error for retired codeindex capability")
        } catch {
            let description = "\(error)"
            XCTAssertTrue(
                description.contains("codeindex") && description.contains("hostCapabilityUnavailable"),
                "expected hostCapabilityUnavailable for codeindex, got \(description)"
            )
        }
    }

    func testBuiltinCallHostCallSecretRoundTripsWithReference() async throws {
        let (server, _, _) = makeServer()
        let provider: any SecretProvider
        #if canImport(Security)
        let keychainProvider: HarnSecretProvider?
        if InMemorySecretProvider.useRealKeychain {
            let real = HarnSecretProvider(servicePrefix: TestKeychainScope.servicePrefix())
            keychainProvider = real
            provider = real
        } else {
            keychainProvider = nil
            provider = InMemorySecretProvider()
        }
        // The explicit deletes below only run when every request succeeds.
        // `handleRequest` throws, so a failure part-way through would leave the
        // written secret in the login Keychain with nothing to remove it.
        defer { try? keychainProvider?.deleteAllCreatedItems() }
        #else
        provider = InMemorySecretProvider()
        #endif
        server.context.secretProvider = provider
        let reference = "keychain://host-roundtrip-\(UUID().uuidString)"
        let secretName = try HarnSecretProvider.parseReference(reference).name

        _ = try await server.handleRequest(ACPRequest(id: 18, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("secret.set"),
                .object([
                    "ref": .string(reference),
                    "value": .string("test-value")
                ])
            ])
        ])))

        let getResult = try await server.handleRequest(ACPRequest(id: 19, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("secret.get"),
                .object([
                    "ref": .string(reference)
                ])
            ])
        ])))
        XCTAssertEqual(getResult.stringValue, "test-value")

        let listResult = try await server.handleRequest(ACPRequest(id: 20, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("secret.list"),
                .object([
                    "name": .string("host-roundtrip-")
                ])
            ])
        ])))
        XCTAssertEqual(listResult.arrayValue?.count, 1)
        XCTAssertEqual(
            listResult.arrayValue?.first?.objectValue?["id"]?.objectValue?["name"]?.stringValue,
            secretName
        )

        _ = try await server.handleRequest(ACPRequest(id: 21, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("secret.delete"),
                .object([
                    "ref": .string(reference)
                ])
            ])
        ])))
        try? await provider.delete(HarnSecretID(namespace: "", name: secretName))
    }

    func testSessionRequestPermissionDeniesPlaceholderSearchPatterns() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 130, method: "session/request_permission", params: .object([
            "options": permissionOptions,
            "toolCall": .object([
                "title": .string("search"),
                "rawInput": .object([
                    "pattern": .string("?")
                ]),
                "_meta": .object(["harn": .object(["toolName": .string("search")])])
            ])
        ]))
        let result = try await server.handleRequest(request)
        assertRejected(result)
        XCTAssertTrue(result["reason"]?.stringValue?.contains("concrete identifier") ?? false)
    }

    func testSessionRequestPermissionAllowsConcreteSearchPatterns() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 131, method: "session/request_permission", params: .object([
            "options": permissionOptions,
            "toolCall": .object([
                "title": .string("search"),
                "rawInput": .object([
                    "pattern": .string("Parse(")
                ]),
                "_meta": .object(["harn": .object(["toolName": .string("search")])])
            ])
        ]))
        let result = try await server.handleRequest(request)
        assertGranted(result)
        XCTAssertNil(result["reason"])
    }

    func testSessionRequestPermissionFailsClosedWhenAllowOnceOptionIsMalformed() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 136, method: "session/request_permission", params: .object([
            "options": .array([
                .object(["kind": .string("allow_once")]),
                .object([
                    "optionId": .string("opaque-reject-fallback"),
                    "name": .string("Reject"),
                    "kind": .string("reject_once")
                ])
            ]),
            "toolCall": .object([
                "title": .string("search"),
                "rawInput": .object(["pattern": .string("Parse(")]),
                "_meta": .object(["harn": .object(["toolName": .string("search")])])
            ])
        ]))

        let result = try await server.handleRequest(request)
        XCTAssertEqual(result["outcome"]?["outcome"]?.stringValue, "selected")
        XCTAssertEqual(result["outcome"]?["optionId"]?.stringValue, "opaque-reject-fallback")
        XCTAssertTrue(result["reason"]?.stringValue?.contains("allow_once") ?? false)
    }

    func testSessionRequestPermissionCancelsDenialWhenRejectOptionIsMalformed() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 137, method: "session/request_permission", params: .object([
            "options": .array([
                .object([
                    "optionId": .string("opaque-allow-once"),
                    "name": .string("Allow once"),
                    "kind": .string("allow_once")
                ]),
                .object([
                    "optionId": .int(42),
                    "name": .string("Reject"),
                    "kind": .string("reject_once")
                ])
            ]),
            "toolCall": .object([
                "title": .string("search"),
                "rawInput": .object(["pattern": .string("?")]),
                "_meta": .object(["harn": .object(["toolName": .string("search")])])
            ])
        ]))

        let result = try await server.handleRequest(request)
        XCTAssertEqual(result["outcome"]?["outcome"]?.stringValue, "cancelled")
        XCTAssertNil(result["outcome"]?["optionId"])
    }

    func testSessionRequestPermissionDeniesWritesOutsideRuntimeGuardPaths() async throws {
        let (server, _, _) = makeServer()
        _ = try await server.handleRequest(
            ACPRequest(id: 132, method: "builtin_call", params: .object([
                "name": .string("host_call"),
                "args": .array([
                    .string("runtime.set_tool_guard"),
                    .object([
                        "mode": .string("allow_write_paths"),
                        "allowed_write_paths": .array([.string("tests/unit/test_target.py")]),
                        "deny_message": .string("Write only the declared target paths.")
                    ])
                ])
            ]))
        )

        let result = try await server.handleRequest(
            ACPRequest(id: 133, method: "session/request_permission", params: .object([
                "options": permissionOptions,
                "toolCall": .object([
                    "title": .string("edit"),
                    "rawInput": .object([
                        "path": .string("tests/unit/test_other.py")
                    ]),
                    "_meta": .object(["harn": .object(["toolName": .string("edit")])])
                ])
            ]))
        )

        assertRejected(result)
        XCTAssertEqual(result["reason"]?.stringValue, "Write only the declared target paths.")
    }

    func testSessionRequestPermissionAllowsWritesInsideRuntimeGuardPaths() async throws {
        let (server, _, _) = makeServer()
        _ = try await server.handleRequest(
            ACPRequest(id: 134, method: "builtin_call", params: .object([
                "name": .string("host_call"),
                "args": .array([
                    .string("runtime.set_tool_guard"),
                    .object([
                        "mode": .string("allow_write_paths"),
                        "allowed_write_paths": .array([.string("tests/unit/test_target.py")]),
                        "deny_message": .string("Write only the declared target paths.")
                    ])
                ])
            ]))
        )

        let result = try await server.handleRequest(
            ACPRequest(id: 135, method: "session/request_permission", params: .object([
                "options": permissionOptions,
                "toolCall": .object([
                    "title": .string("edit"),
                    "rawInput": .object([
                        "path": .string("./tests/unit/test_target.py")
                    ]),
                    "_meta": .object(["harn": .object(["toolName": .string("edit")])])
                ])
            ]))
        )

        assertGranted(result)
        XCTAssertNil(result["reason"])
    }

    // The foreground `process.exec` Swift spawn path (`runProcessExec`) and its
    // host-side catastrophic floor were retired in PR-1: foreground exec now
    // routes through harn-hostlib `run_command`. The spawn behaviors these tests
    // covered — stdout/stderr capture, nonzero exit, argv PATH resolution,
    // timeout SIGKILL escalation, large-output artifact spillover, and sensitive
    // env scrubbing — now live in hostlib and are covered by harn conformance
    // plus the Burin deny-probe matrix pipeline test. (Env-scrubbing parity under
    // `env_mode: patch` was re-verified against hostlib during the migration.)

    /// A path-only shell descriptor (no `id`/`label`) flows into the resolved
    /// invocation: the user-supplied path becomes `program`, `default_args`
    /// is used when login is off, and `command_arg_index` points at the
    /// trailing command. Tested via `process.shell_invocation` so the
    /// assertion is on the resolution shape, not on a spawned subprocess —
    /// the original `process.exec`-spawning version flaked on loaded macOS
    /// runners (Gatekeeper first-touch + 20s wall-clock wait).
    func testProcessShellInvocationHonorsCustomPathDescriptor() async throws {
        let (server, _, _) = makeServer()
        let customPath = "/usr/local/bin/my-shell"
        let result = try await processShellInvocation(server, [
            "shell": .object([
                "path": .string(customPath),
                "default_args": .array([.string("-c")])
            ]),
            "command": .string("printf 'chosen'")
        ])

        XCTAssertEqual(result["program"]?.stringValue, customPath)
        XCTAssertEqual(
            result["args"]?.arrayValue?.compactMap(\.stringValue),
            ["-c", "printf 'chosen'"]
        )
        XCTAssertEqual(result["command_arg_index"]?.intValue, 1)
        XCTAssertEqual(result["shell"]?.objectValue?["path"]?.stringValue, customPath)
        XCTAssertEqual(
            result["shell"]?.objectValue?["default_args"]?.arrayValue?.compactMap(\.stringValue),
            ["-c"]
        )
    }

    func testBuiltinCallHostCallProcessListShells() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 140, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("process.list_shells"),
                .object([:])
            ])
        ]))

        let result = try await server.handleRequest(request)
        let shells = try XCTUnwrap(result["shells"]?.arrayValue)
        XCTAssertFalse(shells.isEmpty)
        let first = try XCTUnwrap(shells.first?.objectValue)
        XCTAssertNotNil(first["id"]?.stringValue)
        XCTAssertNotNil(first["label"]?.stringValue)
        XCTAssertNotNil(first["path"]?.stringValue)
        XCTAssertNotNil(first["platform"]?.stringValue)
        XCTAssertEqual(first["available"]?.boolValue, true)
        XCTAssertNotNil(first["default_args"]?.arrayValue)
        XCTAssertNotNil(first["login_args"]?.arrayValue)
        XCTAssertNotNil(result["default_shell_id"]?.stringValue)
    }

    func testBuiltinCallHostCallProcessShellInvocation() async throws {
        #if os(Windows)
        throw XCTSkip("uses Unix shell arguments")
        #else
        let shell = try makeExecutableShell(named: "zsh")
        defer { try? FileManager.default.removeItem(at: shell.deletingLastPathComponent()) }
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 141, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("process.shell_invocation"),
                .object([
                    "shell": .object([
                        "id": .string("zsh"),
                        "path": .string(shell.path),
                        "default_args": .array([.string("-c")]),
                        "login_args": .array([.string("-l"), .string("-c")]),
                        "supports_login": .bool(true),
                        "supports_interactive": .bool(true)
                    ]),
                    "command": .string("printf ok"),
                    "login": .bool(true)
                ])
            ])
        ]))

        let result = try await server.handleRequest(request)
        XCTAssertEqual(result["program"]?.stringValue, shell.path)
        XCTAssertEqual(result["args"]?.arrayValue?.compactMap(\.stringValue), ["-l", "-c", "printf ok"])
        XCTAssertEqual(result["command_arg_index"]?.intValue, 2)
        XCTAssertEqual(result["shell"]?.objectValue?["id"]?.stringValue, "zsh")
        #endif
    }

    /// A descriptor with both `default_args` and `login_args` honors the
    /// `login` flag: login-off resolves to default_args, login-on resolves
    /// to login_args (when `supports_login` is true). Same deterministic
    /// shape assertion as above — no subprocess spawn, so no wall-clock
    /// race against a brand-new executable on the macOS runner.
    func testProcessShellInvocationLoginGatesArgsSelection() async throws {
        let (server, _, _) = makeServer()
        let customPath = "/usr/local/bin/my-shell"
        let shellObject: ACPValue = .object([
            "path": .string(customPath),
            "default_args": .array([.string("-c")]),
            "login_args": .array([.string("-l"), .string("-c")]),
            "supports_login": .bool(true),
            "supports_interactive": .bool(true)
        ])

        let nonLogin = try await processShellInvocation(server, [
            "shell": shellObject,
            "command": .string("printf chosen"),
            "login": .bool(false)
        ])
        XCTAssertEqual(nonLogin["program"]?.stringValue, customPath)
        XCTAssertEqual(
            nonLogin["args"]?.arrayValue?.compactMap(\.stringValue),
            ["-c", "printf chosen"]
        )
        XCTAssertEqual(nonLogin["command_arg_index"]?.intValue, 1)

        let login = try await processShellInvocation(server, [
            "shell": shellObject,
            "command": .string("printf chosen"),
            "login": .bool(true)
        ])
        XCTAssertEqual(login["program"]?.stringValue, customPath)
        XCTAssertEqual(
            login["args"]?.arrayValue?.compactMap(\.stringValue),
            ["-l", "-c", "printf chosen"]
        )
        XCTAssertEqual(login["command_arg_index"]?.intValue, 2)
    }

    // Note: `workspace.read_text_state` is no longer a host primitive (issue #295 Phase 2).
    // `host_read_text_state` in `lib/host/workspace.harn` now uses native `file_exists` +
    // `read_file` builtins that execute in the Rust VM without a Swift round-trip.

    // Note: `workspace.patch_text` is no longer a host primitive. The
    // Harn-side `edit_patch_workflow` in `lib/tools/edit-patch.harn`
    // composes an exact_patch edit from `workspace.read_text` +
    // `workspace.write_text`, with fuzzy fallbacks handled entirely in
    // Harn and coverage in `tests/test_edit_pipeline.harn`.

    // Note: the ast.replace_body primitive has moved to Harn as
    // ast_replace_function_body in lib/tools/ast.harn. End-to-end
    // coverage lives in Sources/BurinCore/Resources/pipeline-tests/tests/test_ast-tools.harn.

    func testBuiltinCallHostCallWorkspaceDelete() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-delete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("obsolete.txt")
        try "bye\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let env = MinimalAgentEnvironment(projectRoot: tmpDir.path)
        let del = CapturingVMDelegate()
        let config = makePipelineConfig()
        let ctx = AgentContext(projectRoot: tmpDir.path, task: "test", config: config)
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let request = ACPRequest(id: 142, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("workspace.delete"),
                .object([
                    "path": .string("obsolete.txt")
                ])
            ])
        ]))
        let result = try await server.handleRequest(request)

        XCTAssertEqual(result["success"]?.boolValue, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testBuiltinCallHostCallWorkspaceMove() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-move-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("Untitled")
        try "draft\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let env = MinimalAgentEnvironment(projectRoot: tmpDir.path)
        let del = CapturingVMDelegate()
        let config = makePipelineConfig()
        let ctx = AgentContext(projectRoot: tmpDir.path, task: "test", config: config)
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let request = ACPRequest(id: 143, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("workspace.move"),
                .object([
                    "path": .string("Untitled"),
                    "new_path": .string("src/routes/subscriptions.ts")
                ])
            ])
        ]))
        let result = try await server.handleRequest(request)

        XCTAssertEqual(result["success"]?.boolValue, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpDir.appendingPathComponent("src/routes/subscriptions.ts").path))
    }

    func testBuiltinCallHostCallWorkspaceCreateDirectory() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-mkdir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let env = MinimalAgentEnvironment(projectRoot: tmpDir.path)
        let del = CapturingVMDelegate()
        let config = makePipelineConfig()
        let ctx = AgentContext(projectRoot: tmpDir.path, task: "test", config: config)
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let request = ACPRequest(id: 144, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("workspace.create_directory"),
                .object([
                    "path": .string("src/routes")
                ])
            ])
        ]))
        let result = try await server.handleRequest(request)

        XCTAssertEqual(result["success"]?.boolValue, true)
        var isDirectory: ObjCBool = false
        let created = tmpDir.appendingPathComponent("src/routes").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: created, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    // apply_cells builtin was removed — tests deleted

    func testBuiltinCallHostCallRuntimeRecordRunUpdatesTrace() async throws {
        let (server, _, bridge) = makeServer()
        let request = ACPRequest(id: 15, method: "builtin_call", params: .object([
            "name": .string("host_call"),
            "args": .array([
                .string("runtime.record_run"),
                .object([
                    "workflow": .string("plan_mode"),
                    "path": .string(".harn-runs/demo.json"),
                    "status": .string("completed"),
                    "fixture_type": .string("replay_fixture")
                ])
            ])
        ]))
        let result = try await server.handleRequest(request)
        XCTAssertEqual(result, .bool(true))
        XCTAssertEqual(bridge.trace.runRecord?.workflow, "plan_mode")
        XCTAssertEqual(bridge.trace.runRecord?.path, ".harn-runs/demo.json")
        XCTAssertTrue(bridge.trace.runRecord?.absolutePath?.hasSuffix("/.harn-runs/demo.json") ?? false)
    }

    func testBuiltinCallUnknown() async throws {
        let (server, _, _) = makeServer()
        let request = ACPRequest(id: 2, method: "builtin_call", params: .object([
            "name": .string("nonexistent"), "args": .array([])
        ]))
        do {
            _ = try await server.handleRequest(request)
            XCTFail("expected hostCapabilityUnavailable")
        } catch HarnVMError.hostCapabilityUnavailable(let name) {
            XCTAssertEqual(name, "nonexistent")
        } catch {
            XCTFail("expected hostCapabilityUnavailable, got \(error)")
        }
    }

    func testSessionUpdate() {
        let (server, del, _) = makeServer()
        // Use an unrecognized update type so it falls into the default branch,
        // which routes non-empty text to agentDidReceiveWarning.
        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("unknown_type"),
            "content": .object(["type": .string("text"), "text": .string("Hello ACP")])
        ]))
        XCTAssertEqual(del.warnings.last, "Hello ACP")
    }

    func testUserMessageSessionUpdateRoutesDeliveredInjectWithRenderedContent() {
        let (server, del, _) = makeServer()

        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("session-1"),
            "update": .object([
                "sessionUpdate": .string("user_message"),
                "messageId": .string("msg-42"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("Check ")]),
                    .object([
                        "type": .string("resource"),
                        "resource": .object([
                            "uri": .string("file:///repo/README.md"),
                            "name": .string("README.md")
                        ])
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(del.deliveredInjectedMessages.count, 1)
        XCTAssertEqual(del.deliveredInjectedMessages.first?.messageId, "msg-42")
        XCTAssertEqual(del.deliveredInjectedMessages.first?.content, "Check file:///repo/README.md")
        XCTAssertTrue(del.warnings.isEmpty)
    }

    func testReminderSessionUpdateRoutesToDelegateAndTranscriptStore() {
        let (server, del, _) = makeServer()
        let store = TranscriptStore()
        server.transcriptStore = store

        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("session-1"),
            "update": .object([
                "sessionUpdate": .string("reminder_emitted"),
                "_meta": .object([
                    "harn": .object([
                        "reminder": .object([
                            "reminderId": .string("reminder-1"),
                            "tags": .array([.string("token_pressure")]),
                            "body": .string("Context is getting full."),
                            "roleHint": .string("developer"),
                            "renderedRole": .string("developer"),
                            "source": .string("stdlib_provider"),
                            "ttlTurns": .int(2)
                        ])
                    ])
                ])
            ])
        ]))

        XCTAssertEqual(del.reminders.last?.body, "Context is getting full.")
        XCTAssertTrue(del.warnings.isEmpty)
        guard case .reminder(let reminder)? = store.entries.first else {
            return XCTFail("expected reminder transcript entry")
        }
        XCTAssertEqual(reminder.tags, ["token_pressure"])
        XCTAssertEqual(reminder.source, "stdlib_provider")
    }

    func testWorkerUpdateRecordsTraceMetadata() {
        let (server, _, bridge) = makeServer()
        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("worker_update"),
            "_meta": .object([
                "harn": .object([
                    "workerId": .string("worker-123"),
                    "workerName": .string("test-worker"),
                    "workerTask": .string("review patch"),
                    "workerMode": .string("edit-subagent.harn"),
                    "event": .string("WorkerCompleted"),
                    "status": .string("completed"),
                    "terminal": .bool(true),
                    "metadata": .object([
                        "artifact_count": .int(3),
                        "has_transcript": .bool(true),
                        "child_run_id": .string("run-abc"),
                        "child_run_path": .string(".harn-runs/run-abc.json")
                    ])
                ])
            ])
        ]))

        guard let update = bridge.trace.workerUpdates.last else {
            return XCTFail("Expected worker update to be recorded")
        }
        XCTAssertEqual(update.workerId, "worker-123")
        XCTAssertEqual(update.workerName, "test-worker")
        XCTAssertEqual(update.status, "completed")
        XCTAssertEqual(update.script, "edit-subagent.harn")
        XCTAssertEqual(update.metadata["task"] as? String, "review patch")
        XCTAssertEqual(update.artifactCount, 3)
        XCTAssertEqual(update.hasTranscript, true)
        XCTAssertEqual(update.childRunId, "run-abc")
        XCTAssertEqual(update.childRunPath, ".harn-runs/run-abc.json")
    }

    func testNestedWorkerUpdateRecordsTraceMetadata() {
        let (server, _, bridge) = makeServer()
        server.handleNotification(method: "session/update", params: .object([
            "sessionId": .string("session-1"),
            "update": .object([
                "sessionUpdate": .string("worker_update"),
                "_meta": .object([
                    "harn": .object([
                        "workerId": .string("worker-nested"),
                        "workerName": .string("nested-worker"),
                        "event": .string("WorkerStarted"),
                        "status": .string("running"),
                        "terminal": .bool(false),
                        "metadata": .object([
                            "artifact_count": .int(1)
                        ])
                    ])
                ])
            ])
        ]))

        guard let update = bridge.trace.workerUpdates.last else {
            return XCTFail("Expected nested worker update to be recorded")
        }
        XCTAssertEqual(update.workerId, "worker-nested")
        XCTAssertEqual(update.workerName, "nested-worker")
        XCTAssertEqual(update.status, "running")
        XCTAssertEqual(update.artifactCount, 1)
    }

    func testWorkerUpdateWithoutEventDoesNotRecord() {
        let (server, _, bridge) = makeServer()
        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("worker_update"),
            "_meta": .object([
                "harn": .object([
                    "workerId": .string("worker-123"),
                    "status": .string("completed")
                ])
            ])
        ]))
        XCTAssertTrue(bridge.trace.workerUpdates.isEmpty)
    }

    func testProgressUpdateReadsHarnMetadata() {
        let (server, del, _) = makeServer()
        server.handleNotification(method: "session/update", params: .object([
            "sessionUpdate": .string("progress"),
            "_meta": .object([
                "harn": .object([
                    "phase": .string("verify"),
                    "message": .string("Running tests"),
                    "progress": .int(2),
                    "total": .int(5)
                ])
            ])
        ]))

        XCTAssertEqual(del.progresses.last?.description, "Running tests")
        XCTAssertEqual(del.progresses.last?.fillsCompleted, 2)
        XCTAssertEqual(del.progresses.last?.fillsTotal, 5)
    }

    func testFSReadFile() async throws {
        let tmpDir = NSTemporaryDirectory() + "harn-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }
        try "hello".write(toFile: tmpDir + "/test.txt", atomically: true, encoding: .utf8)

        let env = MinimalAgentEnvironment(projectRoot: tmpDir)
        let del = CapturingVMDelegate()
        let config = makePipelineConfig()
        let ctx = AgentContext(projectRoot: tmpDir, task: "test", config: config)
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let request = ACPRequest(id: 1, method: "fs/read_text_file", params: .object(["path": .string("test.txt")]))
        let result = try await server.handleRequest(request)
        XCTAssertEqual(result["content"]?.stringValue, "hello")
    }

    func testFSReadAndListAllowReadOnlyAdditionalRoot() async throws {
        let tmpDir = NSTemporaryDirectory() + "harn-test-\(UUID().uuidString)"
        let readonlyRoot = NSTemporaryDirectory() + "harn-readonly-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: readonlyRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: tmpDir)
            try? FileManager.default.removeItem(atPath: readonlyRoot)
        }
        try "hello".write(toFile: readonlyRoot + "/test.txt", atomically: true, encoding: .utf8)

        let env = MinimalAgentEnvironment(projectRoot: tmpDir)
        let executor = CoreToolExecutor(projectRoot: tmpDir)
        executor.applyWorkspace(
            projectRoot: tmpDir,
            additionalRoots: [],
            readOnlyAdditionalRoots: [readonlyRoot]
        )
        env.toolExecutor = executor
        let del = CapturingVMDelegate()
        let config = makePipelineConfig()
        let ctx = AgentContext(projectRoot: tmpDir, task: "test", config: config)
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let readRequest = ACPRequest(
            id: 1,
            method: "fs/read_text_file",
            params: .object(["path": .string(readonlyRoot + "/test.txt")])
        )
        let readResult = try await server.handleRequest(readRequest)
        XCTAssertEqual(readResult["content"]?.stringValue, "hello")

        let listRequest = ACPRequest(
            id: 2,
            method: "fs/list_directory",
            params: .object(["path": .string(readonlyRoot)])
        )
        let listResult = try await server.handleRequest(listRequest)
        let names = listResult["entries"]?.arrayValue?.compactMap { entry in
            entry.objectValue?["name"]?.stringValue
        }
        XCTAssertEqual(names, ["test.txt"])
        XCTAssertNotNil(executor.validatePathInProject(readonlyRoot + "/test.txt"))
    }
}
