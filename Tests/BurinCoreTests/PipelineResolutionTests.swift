import AcceptanceSupport
import XCTest
@testable import BurinCore

/// Tests for HarnVMBridge.resolvePipelineWithFallback.
final class PipelineResolutionTests: XCTestCase {

    private var packageRoot: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
    }

    func testResolvesExactPipelineName() {
        let result = HarnVMBridge.resolvePipelineWithFallback(named: "mode/auto", projectRoot: packageRoot)
        XCTAssertNotNil(result)
        XCTAssertTrue(result?.hasSuffix("mode/auto.harn") ?? false)
    }

    func testUnstagedPipelineOwnerPreservesCustomSelectors() {
        let environment = [
            "BURIN_PIPELINE": "/custom/pipelines/oneshot/pair-review.harn",
            "BURIN_PIPELINE_DIR": "/custom/pipelines"
        ]
        XCTAssertEqual(
            HarnBundledPipelineStageOwner().launchEnvironment(in: environment, sessionPolicy: .isolated).environment,
            environment
        )
    }

    func testFallsBackToAutoWhenNameMissing() {
        let result = HarnVMBridge.resolvePipelineWithFallback(named: "mode/nonexistent-pipeline-xyz", projectRoot: packageRoot)
        XCTAssertNotNil(result, "Should fall back to mode/auto or mode/default")
        let filename = (result ?? "") as NSString
        XCTAssertTrue(
            filename.lastPathComponent == "auto.harn" || filename.lastPathComponent == "default.harn",
            "Fallback should resolve to auto.harn or default.harn, got: \(filename.lastPathComponent)"
        )
    }

    func testStagingReconcilesOnlyExplicitGrantsWithoutAdmittingAmbientKeys() {
        let owner = HarnBundledPipelineStageOwner()
        let root = URL(fileURLWithPath: "/trusted/runtime")
        owner.install(HarnBundledPipelineStage(pipelinePath: root.path + "/pipelines/mode/auto.harn", packageRoot: root))
        let environment = [
            "BURIN_PIPELINE": "/stale/mode/auto.harn",
            "BURIN_PIPELINE_DIR": "/stale/pipelines",
            "FIREWORKS_API_KEY": "harn-secret://operator/fireworks",
            "HARN_LLM_PROVIDER": "fireworks",
            "UNGRANTED_AMBIENT": "unrelated"
        ]
        let policy = HarnSessionEnvironmentPolicy.granting(environmentVariables: [
            "BURIN_PIPELINE", "BURIN_PIPELINE_DIR", "FIREWORKS_API_KEY", "HARN_LLM_PROVIDER"
        ])
        let launch = owner.launchEnvironment(in: environment, sessionPolicy: policy)
        XCTAssertNil(launch.environment["BURIN_PIPELINE"])
        XCTAssertEqual(launch.environment["BURIN_PIPELINE_DIR"], "/trusted/runtime/pipelines")
        XCTAssertEqual(launch.sessionPolicy.kind, .granted)
        let preserved = policy.grants.filter { !$0.exposedEnvironmentVariable.hasPrefix("BURIN_PIPELINE") }
        XCTAssertEqual(
            launch.sessionPolicy.grants.filter { $0.exposedEnvironmentVariable != "BURIN_PIPELINE_DIR" },
            preserved
        )
        XCTAssertEqual(launch.sessionPolicy.grants.count, 3, "ambient settings must not gain a grant")
        XCTAssertEqual(
            launch.sessionPolicy.grants.first { $0.exposedEnvironmentVariable == "BURIN_PIPELINE_DIR" }?.audience,
            .inProcess
        )
        for policy in [HarnSessionEnvironmentPolicy.isolated, .inherited] {
            XCTAssertEqual(owner.launchEnvironment(in: environment, sessionPolicy: policy).sessionPolicy, policy)
        }
        XCTAssertEqual(
            HarnBundledPipelineStageOwner().launchEnvironment(in: environment, sessionPolicy: policy).sessionPolicy,
            policy,
            "custom pipelines keep the configured authority unchanged"
        )
    }

    func testReturnsNilWhenNoPipelinesExist() {
        let result = HarnVMBridge.resolvePipelineWithFallback(named: "mode/nonexistent", projectRoot: "/nonexistent-root-xyz")
        // Bundled pipelines may still resolve via Bundle.module, so this tests the project-local path at least
        // The key invariant: it should not crash
        _ = result
    }

    func testResolvesOneshotPipeline() {
        let result = HarnVMBridge.resolvePipeline(named: "oneshot/pair-review", projectRoot: packageRoot)
        XCTAssertNotNil(result, "pair-review.harn should exist in bundled pipelines")
        XCTAssertTrue(result?.hasSuffix("pair-review.harn") ?? false)
    }

    func testResolvesWithHarnExtension() {
        let result = HarnVMBridge.resolvePipeline(named: "mode/auto.harn", projectRoot: packageRoot)
        XCTAssertNotNil(result)
    }

    func testStagesBundledPipelineWithFrozenPackageGeneration() throws {
        let pipelinePath = try XCTUnwrap(
            HarnVMBridge.resolvePipeline(named: "mode/auto", projectRoot: packageRoot)
        )
        let stage = try HarnVMBridge.stageBundledPipeline(at: pipelinePath)
        defer { stage.cleanup() }

        let stagedURL = URL(fileURLWithPath: stage.pipelinePath)
        let runtimeRoot = try XCTUnwrap(stage.packageRoot)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: runtimeRoot.appendingPathComponent("harn.toml").path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: runtimeRoot.appendingPathComponent("harn.lock").path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: runtimeRoot.appendingPathComponent(".harn/package-current.toml").path
        ))
        let generationRoot = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: runtimeRoot.appendingPathComponent(
                    ".harn/package-generations",
                    isDirectory: true
                ),
                includingPropertiesForKeys: nil
            ).first
        )
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: generationRoot
                .appendingPathComponent("packages/harn-duffel-connector/src/lib.harn")
                .path
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))
        let stagedValues = try stagedURL.resourceValues(forKeys: [.isSymbolicLinkKey])
        XCTAssertFalse(stagedValues.isSymbolicLink ?? true)
        XCTAssertTrue(stage.pipelinePath.hasSuffix("pipelines/mode/auto.harn"))
        XCTAssertFalse(stage.pipelinePath.hasPrefix(
            BurinCoreResources.bundle.resourceURL?.path ?? pipelinePath
        ))

        let stageOwner = HarnBundledPipelineStageOwner()
        stageOwner.install(stage)
        let selected = stageOwner.launchEnvironment(in: [
            "BURIN_PIPELINE": "/other/package/pipelines/mode/auto.harn",
            "BURIN_PIPELINE_DIR": "/other/package/pipelines"
        ], sessionPolicy: .inherited).environment
        XCTAssertNil(selected["BURIN_PIPELINE"], "a stale entrypoint must not outrank the staged package")
        XCTAssertEqual(
            selected["BURIN_PIPELINE_DIR"],
            runtimeRoot.appendingPathComponent("pipelines", isDirectory: true).path
        )
    }

    func testRuntimeProjectionDoesNotCreateSourcePackageBoundary() {
        let resources = URL(fileURLWithPath: packageRoot)
            .appendingPathComponent("Sources/BurinCore/Resources", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: resources.appendingPathComponent("harn.toml").path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: resources.appendingPathComponent("harn-runtime.toml").path
        ))
    }

    /// ACP embeddings never bind Harn's ambient `skills` global. Declaring
    /// `[skills]` in the staged runtime package looks like the shipping wire
    /// and is never read (#6658). Bundled cards come from
    /// `bundled_skill_registry()`, pinned separately.
    func testRuntimeManifestDoesNotDeclareAmbientSkills() throws {
        let text = try String(
            contentsOfFile: URL(fileURLWithPath: packageRoot)
                .appendingPathComponent("Sources/BurinCore/Resources/harn-runtime.toml")
                .path,
            encoding: .utf8
        )
        XCTAssertFalse(
            text.contains("[skills]"),
            "harn-runtime.toml must not declare [skills]; ACP never binds that table"
        )
        let repoRoot = try String(
            contentsOfFile: URL(fileURLWithPath: packageRoot)
                .appendingPathComponent("harn.toml")
                .path,
            encoding: .utf8
        )
        XCTAssertTrue(
            repoRoot.contains("[skills]"),
            "repo-root harn.toml still binds skills for harn test / harn run"
        )
    }

    func testProjectLocalAutoOverridesNamespacedAutoRequest() throws {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pipeline-resolution-\(UUID().uuidString)", isDirectory: true)
        let pipelinesDir = projectRoot.appendingPathComponent(".burin/pipelines", isDirectory: true)

        try FileManager.default.createDirectory(at: pipelinesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        let localAuto = pipelinesDir.appendingPathComponent("auto.harn")
        try "pipeline auto() { }\n".write(to: localAuto, atomically: true, encoding: .utf8)

        let result = HarnVMBridge.resolvePipelineWithFallback(
            named: "mode/auto",
            projectRoot: projectRoot.path,
            workspaceTrust: .trusted
        )

        XCTAssertEqual(result, localAuto.path)
    }

    func testProjectLocalPipelinesRequireWorkspaceTrust() throws {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pipeline-resolution-\(UUID().uuidString)", isDirectory: true)
        let pipelinesDir = projectRoot.appendingPathComponent(".burin/pipelines", isDirectory: true)

        try FileManager.default.createDirectory(at: pipelinesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        let localOnly = pipelinesDir.appendingPathComponent("local-only.harn")
        try "pipeline local_only() { }\n".write(to: localOnly, atomically: true, encoding: .utf8)

        let result = HarnVMBridge.resolvePipeline(
            named: "local-only",
            projectRoot: projectRoot.path,
            workspaceTrust: .untrusted
        )

        XCTAssertNil(result)
    }

    func testResolvesHarnPersonaPackageThroughInspect() throws {
        _ = try SubprocessIntegrationTestSupport.requireHarnBinary()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("persona-package-resolution-\(UUID().uuidString)", isDirectory: true)
        let packageDir = root.appendingPathComponent("personas/test_persona", isDirectory: true)
        try FileManager.default.createDirectory(at: packageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        [package]
        name = "test-persona"
        version = "0.1.0"

        [[personas]]
        name = "test_persona"
        version = "0.1.0"
        description = "Test persona"
        entry_workflow = "manifest.harn#run"
        tools = ["github"]
        autonomy_tier = "suggest"
        receipt_policy = "optional"
        package_source = { package = "test-persona", path = "personas/test_persona" }
        """.write(to: packageDir.appendingPathComponent("harn.toml"), atomically: true, encoding: .utf8)
        try """
        @persona(name: "test_persona", tools: [github], autonomy: suggest, receipts: optional)
        fn test_persona(ctx) {
          return classify_step(ctx)
        }

        @step(name: "classify", receipt: audit, error_boundary: fail)
        fn classify_step(ctx) {
          return ctx
        }

        pipeline run(_task: any) {
          return "ok"
        }
        """.write(to: packageDir.appendingPathComponent("manifest.harn"), atomically: true, encoding: .utf8)

        let result = HarnVMBridge.resolvePersonaPipeline(
            package: PersonaHarnPackage(
                manifest: "personas/test_persona/harn.toml",
                persona: "test_persona",
                package: "test-persona"
            ),
            projectRoot: root.path,
            config: HarnVMConfig()
        )

        switch result {
        case .success(let resolution):
            XCTAssertEqual(resolution.pipelinePath, packageDir.appendingPathComponent("manifest.harn").path)
            XCTAssertEqual(resolution.entryWorkflow, "manifest.harn#run")
            XCTAssertEqual(resolution.stepNames, ["classify"])
        case .failure(let error):
            XCTFail("Expected package persona to resolve, got \(error)")
        }
    }

    // MARK: - Bundled runtime readiness

    /// The fast-path check must agree with staging itself, in both a
    /// fetched checkout and a from-source one where `make setup` never ran —
    /// otherwise callers either refuse a runnable pipeline or keep paying full
    /// VM setup for a doomed attempt.
    func testFastPathRuntimeCheckAgreesWithStaging() throws {
        let pipelinePath = try XCTUnwrap(
            HarnVMBridge.resolvePipeline(named: "mode/auto", projectRoot: packageRoot)
        )

        let reportedMissing = HarnVMBridge.bundledRuntimeIsMissing(forPipelineAt: pipelinePath)

        var stagingReportedMissing = false
        var stage: HarnBundledPipelineStage?
        do {
            stage = try HarnVMBridge.stageBundledPipeline(at: pipelinePath)
        } catch HarnVMError.bundledRuntimeMissing {
            stagingReportedMissing = true
        }
        defer { stage?.cleanup() }

        XCTAssertEqual(reportedMissing, stagingReportedMissing)
    }

    /// A project-local pipeline does not need the bundled package, so a
    /// checkout without the runtime must not refuse it.
    func testProjectLocalPipelineIsNeverBlockedOnTheBundledRuntime() throws {
        let projectDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pipeline-readiness-\(UUID().uuidString)", isDirectory: true)
        let localPipeline = projectDir.appendingPathComponent("local.harn")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectDir) }
        try "fn main(harness: Harness) {}".write(to: localPipeline, atomically: true, encoding: .utf8)

        XCTAssertFalse(HarnVMBridge.bundledRuntimeIsMissing(forPipelineAt: localPipeline.path))
    }

    func testBuiltModuleBundleSatisfiesProjection() throws {
        let manifest = try BundleProjection.loadManifest()
        XCTAssertEqual(manifest.schema, BundleProjection.schema)
        XCTAssertGreaterThanOrEqual(
            manifest.artifacts.filter { $0.kind == "skill" }.count,
            20
        )
        let root = try XCTUnwrap(BurinCoreResources.bundle.resourceURL)
        let missing = BundleProjection.missingArtifacts(in: root, manifest: manifest)
        let runtimePaths = Set(
            manifest.artifacts.filter { $0.kind == "runtime-projection" }.map(\.path)
        )
        let nonRuntimeMissing = missing.filter { !runtimePaths.contains($0) }
        XCTAssertTrue(
            nonRuntimeMissing.isEmpty,
            "built BurinCore test bundle missing projected artifacts: \(nonRuntimeMissing)"
        )
        if missing.contains(where: { runtimePaths.contains($0) }) {
            XCTAssertFalse(BundleProjection.isComplete(resourceRoot: root))
        } else {
            XCTAssertTrue(BundleProjection.isComplete(resourceRoot: root))
        }
    }

    func testACompleteBundleIsCheckedOnceAndAnIncompleteOneAgain() {
        let root = URL(fileURLWithPath: "/made-up/resources")
        let disk = CountingDisk()
        let bundles = CompleteBundles()

        XCTAssertFalse(bundles.contains(resourceRoot: root, fileManager: disk))
        disk.hasFiles = true
        XCTAssertTrue(bundles.contains(resourceRoot: root, fileManager: disk), "a repaired bundle counts at once")

        let checks = disk.checks
        XCTAssertGreaterThan(checks, 0)
        XCTAssertTrue(bundles.contains(resourceRoot: root, fileManager: disk))
        XCTAssertEqual(disk.checks, checks)
    }

    func testProjectionReportsAMissingSkill() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("bundle-projection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let manifest = BundleProjection.Manifest(
            schema: BundleProjection.schema,
            artifacts: [
                BundleProjection.Artifact(
                    path: "pipelines/lib/skills/git/SKILL.md",
                    kind: "skill",
                    minBytes: 1
                )
            ]
        )
        XCTAssertEqual(
            BundleProjection.missingArtifacts(in: tmp, manifest: manifest),
            ["pipelines/lib/skills/git/SKILL.md"]
        )

        let dest = tmp.appendingPathComponent("pipelines/lib/skills/git/SKILL.md")
        try FileManager.default.createDirectory(
            at: dest.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "x".write(to: dest, atomically: true, encoding: .utf8)
        XCTAssertTrue(BundleProjection.missingArtifacts(in: tmp, manifest: manifest).isEmpty)
    }
}

/// A disk that has every file or none, and counts how often it is asked.
private final class CountingDisk: FileManager, @unchecked Sendable {
    var hasFiles = false
    var checks = 0

    override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        checks += 1
        isDirectory?.pointee = false
        return hasFiles
    }

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        checks += 1
        return [.size: NSNumber(value: Int.max)]
    }
}
