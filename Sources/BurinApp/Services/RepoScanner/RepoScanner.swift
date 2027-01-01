//
//  RepoScanner.swift
//  burin
//
//  Thin UI wrapper around BurinCore's Harn-backed scanner. Scan semantics,
//  persistence, and metadata generation live in HarnHostlibScanner; this
//  wrapper just publishes progress + result for SwiftUI consumers.
//

import BurinCore
import Foundation
import os

private let logger = Logger(subsystem: "com.burin.code", category: "RepoScanner")
private let defaultScannerStartupDelayNanos: UInt64 = 1_500_000_000

@MainActor
class RepoScanner: ObservableObject {
    static let shared = RepoScanner()
    typealias ScanProvider = @MainActor (
        _ projectRoot: String,
        _ onProgress: @escaping @Sendable (ScanProgress) -> Void
    ) async -> ScanResult?
    typealias CacheLoader = @Sendable (_ projectRoot: String) -> ScanResult?

    @Published var progress = ScanProgress()
    @Published var isScanning = false
    @Published var scanResult: ScanResult?

    var startupScanDelayNanoseconds: UInt64

    private var projectRoot: String = ""
    private let scanProvider: ScanProvider
    private let cacheLoader: CacheLoader
    private let mayScan: (String) -> Bool
    private var scanTask: Task<Void, Never>?
    private var scheduledScanTask: Task<Void, Never>?
    /// Reads the last saved scan. Decoding it and listing the project's files
    /// can take seconds in a large project, so neither runs on the main actor.
    private var cacheTask: Task<Void, Never>?
    private var activeScanShowsProgress = false

    init(
        startupScanDelayNanoseconds: UInt64 = defaultScannerStartupDelayNanos,
        scanProvider: @escaping ScanProvider = RepoScanner.defaultScanProvider,
        // The most recent saved scan, even one that needs a refresh.
        cacheLoader: @escaping CacheLoader = { ScanResultCache.loadLastKnown(projectRoot: $0) },
        mayScan: @escaping (String) -> Bool = { WorkspaceTrustStore.shared.allowsProjectPrograms(in: $0) }
    ) {
        self.mayScan = mayScan
        self.startupScanDelayNanoseconds = startupScanDelayNanoseconds
        self.scanProvider = scanProvider
        self.cacheLoader = cacheLoader
    }

    func configure(projectRoot: String) {
        if self.projectRoot != projectRoot {
            scanTask?.cancel()
            scheduledScanTask?.cancel()
            cacheTask?.cancel()
            cacheTask = nil
            progress = ScanProgress()
            isScanning = false
            scanResult = nil
            activeScanShowsProgress = false
        }
        self.projectRoot = projectRoot

        guard !projectRoot.isEmpty, scanResult == nil, cacheTask == nil else { return }
        let load = cacheLoader
        cacheTask = Task { [weak self] in
            let cached = await Task.detached(priority: .userInitiated) { load(projectRoot) }.value
            guard !Task.isCancelled, let self, let cached else { return }
            publishCachedResult(cached, for: projectRoot)
        }
    }

    /// The current result, once the saved scan has had its chance to load.
    func resultAfterLoadingCache() async -> ScanResult? {
        await cacheTask?.value
        return scanResult
    }

    /// Does nothing, and shows nothing, until the folder is trusted. Giving
    /// trust configures the project's services again, which starts the scan.
    func scan() {
        guard !projectRoot.isEmpty, mayScan(projectRoot) else { return }

        scanTask?.cancel()
        scheduledScanTask?.cancel()

        let root = projectRoot
        let delay = startupScanDelayNanoseconds
        let cacheTask = cacheTask
        scheduledScanTask = Task { [weak self] in
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
            }
            // A saved result decides whether this scan shows progress, and
            // must not arrive after the fresh one.
            await cacheTask?.value

            guard !Task.isCancelled, let self else { return }
            beginScheduledScan(for: root, showProgress: scanResult == nil)
        }
    }

    private func beginScheduledScan(for root: String, showProgress: Bool) {
        guard projectRoot == root else { return }

        activeScanShowsProgress = showProgress
        if showProgress {
            isScanning = true
            progress = ScanProgress()
        }

        let scanProvider = scanProvider
        scanTask = Task.detached(priority: .utility) { [weak self, scanProvider] in
            let result = await scanProvider(root) { [weak self] progress in
                Task { @MainActor in
                    self?.publish(progress: progress, for: root)
                }
            }
            guard !Task.isCancelled else { return }
            guard let result else {
                await self?.finishUnavailableScan(for: root)
                return
            }
            await self?.finishScan(result, for: root)
        }
    }

    private static func defaultScanProvider(
        projectRoot: String,
        onProgress: @escaping @Sendable (ScanProgress) -> Void
    ) async -> ScanResult? {
        // Build and run the non-Sendable scanner inside a detached task so it
        // never crosses the main-actor boundary this provider is isolated to.
        await Task.detached(priority: .utility) {
            let scanner = HarnHostlibScanner(projectRoot: projectRoot)
            scanner.onProgress = onProgress
            return await scanner.scan()
        }.value
    }

    private func publish(progress: ScanProgress, for root: String) {
        guard projectRoot == root else { return }
        guard activeScanShowsProgress else { return }
        self.progress = progress
    }

    private func finishScan(_ result: ScanResult, for root: String) {
        guard projectRoot == root else { return }
        scanResult = result
        if activeScanShowsProgress {
            progress.phase = .complete
            progress.filesDiscovered = result.files.count
            progress.symbolsFound = result.symbols.count
            isScanning = false
        }
        activeScanShowsProgress = false
    }

    private func finishUnavailableScan(for root: String) {
        guard projectRoot == root else { return }
        if var prior = scanResult, prior.scanCoverage != .unavailable {
            prior.scanCoverage = .stale
            if !ScanResultCache.markStale(projectRoot: root) {
                logger.warning("Harn scanner unavailable; could not persist stale scan coverage")
            }
            logger.error("Harn scanner unavailable; retaining cached repo evidence as stale")
            finishScan(prior, for: root)
        } else {
            logger.error("Harn scanner unavailable; publishing unavailable repo index")
            finishScan(ScanResult.empty(projectRoot: root), for: root)
        }
    }

    private func publishCachedResult(_ result: ScanResult, for root: String) {
        guard projectRoot == root, scanResult == nil else { return }
        scanResult = result
        progress.phase = .complete
        progress.filesDiscovered = result.files.count
        progress.filesProcessed = result.files.count
        progress.symbolsFound = result.symbols.count
    }
}
