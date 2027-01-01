//
//  SubprocessIntegrationTestSupport.swift
//  AcceptanceSupport
//
//  Shared opt-in policy for tests that launch a long-lived or cold-starting
//  Harn child. A child process can crash the parent xctest worker under shared
//  runner load, so these tests are left out of a plain `make swift-test`.
//
//  `make swift-test-all` sets BURIN_RUN_HARN_SUBPROCESS_TESTS=1 to run them.
//

import BurinCore
import Foundation
import XCTest

public enum SubprocessIntegrationTestSupportError: Error, CustomStringConvertible {
    case missingBundledBinary(String)

    public var description: String {
        switch self {
        case .missingBundledBinary(let name):
            return "bundled `\(name)` is missing inside the subprocess integration lane"
        }
    }
}

public enum SubprocessIntegrationTestSupport {
    public static let optInEnvKey = "BURIN_RUN_HARN_SUBPROCESS_TESTS"

    /// Encode a filesystem path for interpolation into a Harn string literal.
    /// JSON's slash escaping is valid JSON but not valid Harn path syntax.
    public static func harnStringLiteral(_ value: String) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: value,
            options: [.fragmentsAllowed, .withoutEscapingSlashes]
        )
        guard let literal = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        return literal
    }

    /// Resolve the runtime module imported by trusted host-dispatch fixtures.
    public static func hostRuntimeModuleLiteral(
        projectRoot: String
    ) throws -> String {
        guard let runtimeModule = HarnVMBridge.resolvePipeline(
            named: "lib/host/runtime",
            projectRoot: projectRoot,
            workspaceTrust: .trusted
        ) else {
            throw SubprocessIntegrationTestSupportError.missingBundledBinary("lib/host/runtime.harn")
        }
        return try harnStringLiteral(runtimeModule)
    }

    /// Mark an integration fixture as an embedder-owned host-dispatch package.
    /// Only these trusted fixtures may import Burin's privileged host adapter.
    public static func writeTrustedHostDispatchManifest(at projectRoot: URL) throws {
        try """
        [package]
        name = "burin-host-dispatch-integration-fixture"

        [check]
        trusted_host_dispatch = true
        """.write(
            to: projectRoot.appendingPathComponent("harn.toml"),
            atomically: true,
            encoding: .utf8
        )
    }

    /// Skip unless the dedicated subprocess lane was explicitly selected.
    public static func requireOptIn(
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment[optInEnvKey] == "1",
            "Spawns a Harn child process, whose crash could end the whole test "
                + "worker. Run it with `make swift-test-all` or \(optInEnvKey)=1.",
            file: file,
            line: line
        )
        // This process already has a Burin home of its own. A program it starts
        // must use the same one, not yours and not another test's.
        setenv("BURIN_HOME", BurinPlatformPaths.burinDirectory, 0)
    }

    /// Resolve a bundled Harn binary only inside the subprocess lane.
    ///
    /// The helper enforces the gate instead of trusting every caller to remember
    /// it. Inside the lane, a missing binary means there is nothing to drive and
    /// would otherwise report a green pass having asserted nothing, the failure
    /// class #5736 was filed under. Fail closed instead: an unpopulated
    /// `Resources/bin` is a broken lane, not an absent capability.
    public static func requireBundledBinary(
        named name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        try requireResolved(
            HarnVMBridge.findBundledBinary(named: name),
            named: name,
            file: file,
            line: line
        )
    }

    /// Resolve the Harn runtime through BurinCore's normal discovery order,
    /// while retaining the same fail-closed subprocess-lane contract.
    public static func requireHarnBinary(
        config: HarnVMConfig = HarnVMConfig(),
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        try requireResolved(
            HarnVMBridge.findHarnBinary(config: config),
            named: "harn",
            file: file,
            line: line
        )
    }

    /// Apply the fail-closed integration-lane contract to a custom resolver.
    public static func requireResolved(
        _ resolved: String?,
        named name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        try requireOptIn(file: file, line: line)
        guard let path = resolved else {
            XCTFail(
                "`\(name)` could not be resolved inside the subprocess integration "
                    + "lane (\(optInEnvKey)=1). Populate Resources/bin with "
                    + "scripts/fetch-harn.sh.",
                file: file,
                line: line
            )
            throw SubprocessIntegrationTestSupportError.missingBundledBinary(name)
        }
        return path
    }
}
