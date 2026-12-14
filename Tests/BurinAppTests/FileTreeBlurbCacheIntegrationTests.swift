import Foundation
import AcceptanceSupport
import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class FileTreeBlurbCacheIntegrationTests: XCTestCase {
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    func testForcedVisibleRefreshReconcilesChangedAuthoredCaptionWithModelsDisabled() async throws {
        let harnBinary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let fixture = try FileTreeBlurbFixture()
        defer { fixture.remove() }
        let previousEnvironment = installCaptionTestEnvironment(
            homePath: fixture.burinHome.path,
            harnBinary: harnBinary
        )
        defer { restoreCaptionTestEnvironment(previousEnvironment) }

        try fixture.writeModelDisabledSettings()
        XCTAssertEqual(BurinPlatformPaths.burinFile("config.json"), fixture.config.path)
        XCTAssertFalse(FileBlurbSettings.load().enabled)
        let readme = fixture.project.appendingPathComponent("README.md")
        try "# Northstar\n\nNorthstar coordinates maintenance across remote field teams.\n"
            .write(to: readme, atomically: true, encoding: .utf8)
        let request = FileTreeBlurbRequest(path: "README.md", kind: "file")
        let cache = FileTreeBlurbCache()

        let initialRefreshSucceeded = await cache.refresh(
            projectRoot: fixture.project.path,
            visible: [request],
            settingsSequence: 1
        )
        XCTAssertTrue(initialRefreshSucceeded)
        let original = try XCTUnwrap(cache.record(for: request.path, kind: request.kind))
        XCTAssertEqual(original.provenance, "repo")
        XCTAssertTrue(original.blurb.contains("Northstar coordinates"), original.blurb)

        try "# Atlas\n\nAtlas helps clinics share updates during overnight shifts.\n"
            .write(to: readme, atomically: true, encoding: .utf8)
        let forcedRefreshSucceeded = await cache.refresh(
            projectRoot: fixture.project.path,
            visible: [request],
            changedAbsolutePaths: [],
            forceVisibleRefresh: true,
            settingsSequence: 1
        )
        XCTAssertTrue(forcedRefreshSucceeded)
        let reconciled = try XCTUnwrap(cache.record(for: request.path, kind: request.kind))
        XCTAssertTrue(reconciled.blurb.contains("Atlas helps clinics"), reconciled.blurb)
        XCTAssertNotEqual(reconciled.contentHash, original.contentHash)

        // The visible row remains processed and unchanged. A repeated forced
        // check must retain the reconciled caption and hash without queueing a
        // visible model fill for a row with authored repository material.
        let unchangedRefreshSucceeded = await cache.refresh(
            projectRoot: fixture.project.path,
            visible: [request],
            changedAbsolutePaths: [],
            forceVisibleRefresh: true,
            settingsSequence: 1
        )
        XCTAssertTrue(unchangedRefreshSucceeded)
        let unchanged = try XCTUnwrap(cache.record(for: request.path, kind: request.kind))
        XCTAssertEqual(unchanged.blurb, reconciled.blurb)
        XCTAssertEqual(unchanged.contentHash, reconciled.contentHash)

        // Drain any cache-scheduled background lane under the explicitly
        // disabled setting and require its real pipeline report to say it did
        // not attempt inference. The cache record itself is the visible-path
        // check; this call also waits behind any in-flight file-blurb lane.
        _ = await cache.refresh(projectRoot: nil, visible: [], settingsSequence: 1)
        let disabledReport = await IncrementalContextMaintenanceCoordinator.runFileBlurbLane(
            projectRoot: fixture.project.path,
            visiblePaths: [request.path]
        )
        let reportData = try XCTUnwrap(disabledReport?.data(using: .utf8))
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: reportData) as? [String: Any])
        XCTAssertEqual(report["reason"] as? String, "off")
        XCTAssertEqual(report["attempted"] as? Int, 0)
    }
}

private struct FileTreeBlurbFixture {
    let root: URL
    let project: URL
    let burinHome: URL
    let config: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-tree-blurb-refresh-\(UUID().uuidString)", isDirectory: true)
        project = root.appendingPathComponent("project", isDirectory: true)
        burinHome = root.appendingPathComponent("burin-home", isDirectory: true)
        config = burinHome.appendingPathComponent("config.json")
        for directory in [project, burinHome] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func writeModelDisabledSettings() throws {
        try """
        {
          "fileBlurbs": {
            "enabled": false,
            "model": "auto",
            "dailySpendCapUSD": 0,
            "maxPathsPerPass": 1,
            "rescanIntervalSeconds": 3600
          }
        }
        """
            .write(to: config, atomically: true, encoding: .utf8)
    }
}

private func installCaptionTestEnvironment(homePath: String, harnBinary: String) -> [(String, String?)] {
    let keys = ["BURIN_HOME", "BURIN_HARN_BINARY", "BURIN_SKIP_KEYCHAIN", "HARN_SECRET_PROVIDERS"]
    let previous = keys.map { ($0, ProcessInfo.processInfo.environment[$0]) }
    _ = setenv("BURIN_HOME", homePath, 1)
    _ = setenv("BURIN_HARN_BINARY", harnBinary, 1)
    _ = setenv("BURIN_SKIP_KEYCHAIN", "1", 1)
    _ = setenv("HARN_SECRET_PROVIDERS", "env", 1)
    return previous
}

private func restoreCaptionTestEnvironment(_ previous: [(String, String?)]) {
    for (key, value) in previous {
        if let value {
            _ = setenv(key, value, 1)
        } else {
            _ = unsetenv(key)
        }
    }
}
