//
//  HarnVMBinaryDiscoveryTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

// MARK: - Binary Discovery

final class HarnVMBinaryDiscoveryTests: XCTestCase {
    func testExplicitPath() {
        XCTAssertEqual(HarnVMBridge.findHarnBinary(config: HarnVMConfig(binaryPath: "/usr/bin/true")), "/usr/bin/true")
    }

    func testEnvironmentOverridePath() {
        let key = "BURIN_HARN_BINARY"
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, "/usr/bin/true", 1)
        defer {
            if let previous {
                setenv(key, previous, 1)
            } else {
                unsetenv(key)
            }
        }

        XCTAssertEqual(
            HarnVMBridge.findHarnBinary(config: HarnVMConfig(searchPATH: false)),
            "/usr/bin/true"
        )
    }

    func testGuardNeuralCompanionOverride() {
        let key = HarnVMBridge.guardNeuralBinaryOverrideEnv
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, "/usr/bin/true", 1)
        defer {
            if let previous {
                setenv(key, previous, 1)
            } else {
                unsetenv(key)
            }
        }

        XCTAssertEqual(
            HarnVMBridge.findGuardNeuralCompanion(config: HarnVMConfig(searchPATH: false)),
            "/usr/bin/true"
        )
    }

    func testGuardNeuralPreferenceRespectsPrimaryOverride() {
        let primaryKey = "BURIN_HARN_BINARY"
        let guardKey = HarnVMBridge.guardNeuralBinaryOverrideEnv
        let previousPrimary = ProcessInfo.processInfo.environment[primaryKey]
        let previousGuard = ProcessInfo.processInfo.environment[guardKey]
        setenv(primaryKey, "/bin/sh", 1)
        setenv(guardKey, "/usr/bin/true", 1)
        defer {
            if let previousPrimary {
                setenv(primaryKey, previousPrimary, 1)
            } else {
                unsetenv(primaryKey)
            }
            if let previousGuard {
                setenv(guardKey, previousGuard, 1)
            } else {
                unsetenv(guardKey)
            }
        }

        XCTAssertEqual(
            HarnVMBridge.findPreferredHarnBinary(
                config: HarnVMConfig(searchPATH: false),
                preferGuardNeural: true
            ),
            "/bin/sh"
        )
    }

    func testBundledBinary() {
        if let result = HarnVMBridge.findBundledBinary(named: "harn") {
            XCTAssertTrue(result.hasSuffix("/harn"))
        }
    }

    func testBundledHarnFamilyAliasesResolveWhenPresent() throws {
        guard let harn = HarnVMBridge.findBundledBinary(named: "harn"),
              let dap = HarnVMBridge.findBundledBinary(named: "harn-dap"),
              let lsp = HarnVMBridge.findBundledBinary(named: "harn-lsp") else {
            throw XCTSkip("bundled harn family binaries not present")
        }

        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: harn))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: dap))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: lsp))
        XCTAssertTrue(dap.hasSuffix("/harn-dap"))
        XCTAssertTrue(lsp.hasSuffix("/harn-lsp"))
    }

    func testUnknownBinaryNil() {
        XCTAssertNil(HarnVMBridge.findBundledBinary(named: "nonexistent"))
    }

    func testResolvedOllamaRuntimeEnvironmentUsesStoredNumCtxWhenEnvMissing() {
        let defaultsKey = "burin_ollamaNumCtx"
        let previous = UserDefaults.standard.object(forKey: defaultsKey)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: defaultsKey)
            }
        }

        UserDefaults.standard.set(131072, forKey: defaultsKey)
        let env = HarnVMBridge.resolvedOllamaRuntimeEnvironment(baseEnvironment: [:])
        XCTAssertEqual(env["OLLAMA_CONTEXT_LENGTH"], "131072")
        XCTAssertEqual(env["HARN_OLLAMA_NUM_CTX"], "131072")
        XCTAssertEqual(env["BURIN_OLLAMA_NUM_CTX"], "131072")
        XCTAssertEqual(env["OLLAMA_HOST"], "http://127.0.0.1:11434")
        for blank in ["", " \n\t"] {
            let resolved = HarnVMBridge.resolvedOllamaRuntimeEnvironment(baseEnvironment: ["OLLAMA_HOST": blank])
            XCTAssertEqual(resolved["OLLAMA_HOST"], env["OLLAMA_HOST"])
        }
        let inherited = OllamaRuntimeSettings.resolvedBaseURL(
            environment: ["OLLAMA_HOST": " \n"], inheritedEnvironment: ["OLLAMA_HOST": " localhost:11439 "]
        )
        let launched = HarnVMBridge.resolvedOllamaRuntimeEnvironment(baseEnvironment: ["OLLAMA_HOST": inherited])
        XCTAssertEqual(launched["OLLAMA_HOST"], "http://localhost:11439")
    }

    func testResolvedOllamaRuntimeEnvironmentPrefersExplicitEnvOverride() {
        let env = HarnVMBridge.resolvedOllamaRuntimeEnvironment(
            baseEnvironment: [
                "HARN_OLLAMA_NUM_CTX": "262144",
                "HARN_OLLAMA_KEEP_ALIVE": "forever"
            ]
        )
        XCTAssertEqual(env["OLLAMA_CONTEXT_LENGTH"], "262144")
        XCTAssertEqual(env["HARN_OLLAMA_NUM_CTX"], "262144")
        XCTAssertEqual(env["OLLAMA_KEEP_ALIVE"], "-1")
    }

    func testRuntimeEnvironmentProvidesCanonicalProjectRoots() {
        let env = HarnVMBridge.runtimeEnvironment(projectRoot: "/tmp/demo-project")
        XCTAssertEqual(env["HARN_PROJECT_ROOT"], "/tmp/demo-project")
        XCTAssertEqual(env["HARN_STATE_DIR"], "/tmp/demo-project/.harn")
        XCTAssertEqual(env["HARN_RUN_DIR"], "/tmp/demo-project/.harn-runs")
        XCTAssertEqual(env["HARN_WORKTREE_DIR"], "/tmp/demo-project/.harn/worktrees")
    }

    func testRuntimeEnvironmentPreservesExplicitOverrides() {
        let env = HarnVMBridge.runtimeEnvironment(
            projectRoot: "/tmp/demo-project",
            baseEnvironment: [
                "HARN_PROJECT_ROOT": "/tmp/override-root",
                "HARN_STATE_DIR": "/tmp/override-state",
                "HARN_RUN_DIR": "/tmp/override-runs",
                "HARN_WORKTREE_DIR": "/tmp/override-worktrees",
                "EXTRA_FLAG": "1"
            ]
        )
        XCTAssertEqual(env["HARN_PROJECT_ROOT"], "/tmp/override-root")
        XCTAssertEqual(env["HARN_STATE_DIR"], "/tmp/override-state")
        XCTAssertEqual(env["HARN_RUN_DIR"], "/tmp/override-runs")
        XCTAssertEqual(env["HARN_WORKTREE_DIR"], "/tmp/override-worktrees")
        XCTAssertEqual(env["EXTRA_FLAG"], "1")
    }

    func testRuntimePathsExposeDerivedStateArtifacts() {
        let paths = HarnVMBridge.runtimePaths(projectRoot: "/tmp/demo-project")
        XCTAssertEqual(paths?.projectRoot, "/tmp/demo-project")
        XCTAssertEqual(paths?.stateRoot, "/tmp/demo-project/.harn")
        XCTAssertEqual(paths?.runRoot, "/tmp/demo-project/.harn-runs")
        XCTAssertEqual(paths?.worktreeRoot, "/tmp/demo-project/.harn/worktrees")
        XCTAssertEqual(paths?.activeRunsRoot, "/tmp/demo-project/.harn/active-runs")
        XCTAssertEqual(paths?.metadataRoot, "/tmp/demo-project/.harn/metadata")
        XCTAssertEqual(
            paths?.statePath(DirectoryMetadataStore.fileName),
            "/tmp/demo-project/.harn/\(DirectoryMetadataStore.fileName)"
        )
    }

    func testRuntimePathsRespectExplicitOverrides() {
        let paths = HarnVMBridge.runtimePaths(
            projectRoot: "/tmp/demo-project",
            environment: [
                "HARN_PROJECT_ROOT": "/tmp/override-root",
                "HARN_STATE_DIR": "/tmp/override-state",
                "HARN_RUN_DIR": "/tmp/override-runs"
            ]
        )
        XCTAssertEqual(paths?.projectRoot, "/tmp/override-root")
        XCTAssertEqual(paths?.stateRoot, "/tmp/override-state")
        XCTAssertEqual(paths?.runRoot, "/tmp/override-runs")
        XCTAssertEqual(paths?.worktreeRoot, "/tmp/override-state/worktrees")
        XCTAssertEqual(paths?.activeRunsRoot, "/tmp/override-state/active-runs")
        XCTAssertEqual(paths?.metadataRoot, "/tmp/override-state/metadata")
    }
}
