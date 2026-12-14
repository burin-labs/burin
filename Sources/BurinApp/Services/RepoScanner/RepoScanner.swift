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

    @Published var progress = ScanProgress()
    @Published var isScanning = false
    @Published var scanResult: ScanResult?

    var startupScanDelayNanoseconds: UInt64

    private var projectRoot: String = ""
    private let scanProvider: ScanProvider
    private var scanTask: Task<Void, Never>?
    private var scheduledScanTask: Task<Void, Never>?
    private var activeScanShowsProgress = false

    init(
        startupScanDelayNanoseconds: UInt64 = defaultScannerStartupDelayNanos,
        scanProvider: @escaping ScanProvider = RepoScanner.defaultScanProvider
    ) {
        self.startupScanDelayNanoseconds = startupScanDelayNanoseconds
        self.scanProvider = scanProvider
    }

    func configure(projectRoot: String) {
        if self.projectRoot != projectRoot {
            scanTask?.cancel()
            scheduledScanTask?.cancel()
            progress = ScanProgress()
            isScanning = false
            scanResult = nil
            activeScanShowsProgress = false
        }
        self.projectRoot = projectRoot

        guard !projectRoot.isEmpty, scanResult == nil else { return }
        if let cached = loadCached() {
            publishCachedResult(cached, for: projectRoot)
        }
    }

    func scan() {
        guard !projectRoot.isEmpty else { return }

        scanTask?.cancel()
        scheduledScanTask?.cancel()

        let root = projectRoot
        let shouldShowProgress = scanResult == nil
        guard startupScanDelayNanoseconds > 0 else {
            beginScheduledScan(for: root, showProgress: shouldShowProgress)
            return
        }

        scheduledScanTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: self?.startupScanDelayNanoseconds ?? 0)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }
            self?.beginScheduledScan(for: root, showProgress: shouldShowProgress)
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

    /// Load a previously persisted scan result from disk using the shared cache policy.
    func loadCached() -> ScanResult? {
        guard !projectRoot.isEmpty else {
            logger.error("Attempted to load cached repo scan without a configured project root")
            return nil
        }

        // The editor should always seed itself from the most recent durable scan
        // it can find, even if that scan needs a background refresh afterward.
        return ScanResultCache.loadLastKnown(projectRoot: projectRoot)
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
        guard projectRoot == root else { return }
        scanResult = result
        progress.phase = .complete
        progress.filesDiscovered = result.files.count
        progress.filesProcessed = result.files.count
        progress.symbolsFound = result.symbols.count
    }
}
