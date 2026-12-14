//
//  DaemonTests+Fixtures.swift
//  BurinCoreTests
//
//  Fixture helpers for DaemonTests.
//

import XCTest
@testable import BurinCore

actor InitializationGate {
    private var released = false
    private var waitingContinuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            waitingContinuation = continuation
        }
    }

    func release() {
        released = true
        waitingContinuation?.resume()
        waitingContinuation = nil
    }
}

extension DaemonTests {

    func waitForDaemonPing(
        _ client: DaemonClient,
        timeout: TimeInterval,
        pollIntervalNanoseconds: UInt64 = 10_000_000
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(Int(timeout * 1_000)))
        while clock.now < deadline {
            if client.ping() {
                return true
            }
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return false
    }

    func makeFixtureScanResult(projectRoot: String) throws -> ScanResult {
        let result = ScanResult(
            project: ProjectMetadata(
                name: (projectRoot as NSString).lastPathComponent,
                rootPath: projectRoot,
                languages: [
                    LanguageStat(name: "typescript", fileCount: 1, lineCount: 1, percentage: 100.0)
                ],
                totalFiles: 1,
                totalLines: 1,
                lastScannedAt: Date()
            ),
            folders: [
                FolderRecord(
                    id: "src",
                    relativePath: "src",
                    fileCount: 1,
                    lineCount: 1,
                    dominantLanguage: "typescript",
                    keySymbolNames: []
                )
            ],
            files: [
                FileRecord(
                    id: "src/value.ts",
                    relativePath: "src/value.ts",
                    fileName: "value.ts",
                    language: "typescript",
                    lineCount: 1,
                    sizeBytes: 23,
                    lastModified: Date(),
                    imports: [],
                    churnScore: 0
                )
            ],
            symbols: [],
            dependencies: [],
            repoMap: ""
        )
        try DirectoryMetadataStore.build(from: result, mergeInto: nil).save(to: projectRoot)
        return result
    }
}
