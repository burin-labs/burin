import XCTest
@testable import BurinCore

/// The staged Harn package is per process: launches reuse it, and a later
/// process removes it only once its owner is gone.
final class HarnBundledRuntimePackageTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("runtime-package-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testBridgeLaunchesReuseOneProcessOwnedPackage() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        let auto = try XCTUnwrap(HarnVMBridge.resolvePipeline(named: "mode/auto", projectRoot: repoRoot))
        let review = try XCTUnwrap(
            HarnVMBridge.resolvePipeline(named: "oneshot/pair-review", projectRoot: repoRoot)
        )
        let first = try HarnBundledRuntimePackage.shared.stage(pipelineAt: auto)
        let second = try HarnBundledRuntimePackage.shared.stage(pipelineAt: review)

        let root = try XCTUnwrap(first.packageRoot)
        XCTAssertEqual(second.packageRoot, root, "a second launch must not copy the package again")
        XCTAssertTrue(second.pipelinePath.hasPrefix(root.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.pipelinePath))
        XCTAssertEqual(
            HarnBundledRuntimePackage.owner(ofDirectoryNamed: root.lastPathComponent),
            .process(ProcessInfo.processInfo.processIdentifier)
        )
    }

    func testGuidanceStagingUsesTheExistingPackageLayout() throws {
        let pipeline = try XCTUnwrap(HarnVMBridge.resolvePipeline(
            named: "internal/workspace-guidance", projectRoot: "", workspaceTrust: .untrusted
        ))
        let owner = HarnBundledRuntimePackage()
        let coldStart = Date()
        let cold = try owner.stage(pipelineAt: pipeline)
        let coldSeconds = Date().timeIntervalSince(coldStart)
        let root = try XCTUnwrap(cold.packageRoot)
        defer { try? FileManager.default.removeItem(at: root) }
        let warmStart = Date()
        let warm = try owner.stage(pipelineAt: pipeline)
        let warmSeconds = Date().timeIntervalSince(warmStart)
        XCTAssertEqual(warm.packageRoot, cold.packageRoot)
        XCTAssertEqual(warm.pipelinePath, cold.pipelinePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("harn.toml").path))
        XCTAssertEqual(cold.pipelinePath, root.appendingPathComponent("pipelines/internal/workspace-guidance.harn").path)
        FileHandle.standardError.write(Data(
            "Workspace guidance phases: cold_stage=\(coldSeconds)s warm_stage=\(warmSeconds)s\n".utf8
        ))
    }

    func testSweepRemovesOnlyPackagesWhoseOwnerIsGone() throws {
        let deadPID: Int32 = 900_001
        let livePID: Int32 = 900_002
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let now = Date()
        let old = now.addingTimeInterval(-(HarnBundledRuntimePackage.unownedPackageRetention + 60))

        let dead = try makePackage("burin-harn-runtime-\(deadPID)-\(UUID().uuidString)")
        let live = try makePackage("burin-harn-runtime-\(livePID)-\(UUID().uuidString)")
        let own = try makePackage("burin-harn-runtime-\(ownPID)-\(UUID().uuidString)")
        let oldUnowned = try makePackage("burin-harn-runtime-\(UUID().uuidString)", modified: old)
        let freshUnowned = try makePackage("burin-harn-runtime-\(UUID().uuidString)")
        let unrelated = try makePackage("burin-harn-runtime-notes", modified: old)
        // A link with a matching name must be skipped, never followed.
        let linkTarget = try makePackage("keep-me", modified: old)
        let link = scratch.appendingPathComponent("burin-harn-runtime-\(deadPID)-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: linkTarget)

        let removed = HarnBundledRuntimePackage.removeStalePackages(
            in: scratch,
            now: now,
            isProcessAlive: { $0 == livePID }
        )

        XCTAssertEqual(
            Set(removed.map(\.lastPathComponent)),
            [dead.lastPathComponent, oldUnowned.lastPathComponent]
        )
        for kept in [live, own, freshUnowned, unrelated, linkTarget] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), kept.lastPathComponent)
        }
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path))
    }

    private func makePackage(_ name: String, modified: Date? = nil) throws -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url.appendingPathComponent("pipelines", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("[package]\n".utf8).write(to: url.appendingPathComponent("harn.toml"))
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return url
    }
}
