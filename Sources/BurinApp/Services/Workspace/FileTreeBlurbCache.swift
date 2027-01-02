import Foundation
import BurinCore
import SwiftUI
import os

private let fileTreeBlurbLogger = Logger(subsystem: "com.burin.code", category: "FileTreeBlurb")
struct FileTreeBlurbRequest: Equatable, Sendable {
    let path: String
    let kind: String
}

struct FileTreeBlurbRecord: Decodable {
    let path: String
    let kind: String
    let blurb: String
    let provenance: String
    let source: String
    let contentHash: String
    let promptVersion: String
    let generatedAt: String

    enum CodingKeys: String, SnakeCaseCodingKey {
        case path, kind, blurb, provenance, source, contentHash, promptVersion, generatedAt
    }
}

private struct FileTreeBlurbRefreshResult: Decodable {
    let ok: Bool
    let records: [FileTreeBlurbRecord]
    let reason: String?
    let moreWork: Bool?
    let retryPending: Bool?
    let resumed: Bool?

    enum CodingKeys: String, SnakeCaseCodingKey { case ok, records, reason, moreWork, retryPending, resumed }
}

/// One start of a caption pipeline. Each costs a Harn process and Git starts.
enum FileTreeCaptionRun: Equatable, Sendable {
    /// Captions the project's own files already hold, for these rows.
    case repository([FileTreeBlurbRequest])
    /// Captions a model writes for these rows.
    case model([String])
    /// The next page of a walk over the whole project.
    case walk

    @Sendable static func start(_ run: Self, projectRoot: String) async -> String? {
        switch run {
        case .repository(let rows):
            let runner = LightweightPipelineRunner(
                projectRoot: projectRoot,
                warningSink: { warning in
                    fileTreeBlurbLogger.error("Repository caption warning: \(warning)")
                }
            )
            return try? await runner.run(
                pipeline: "infra/path-blurbs",
                input: .dict(["paths": .list(rows.map { row in
                    .dict(["path": .string(row.path), "kind": .string(row.kind)])
                })]),
                timeout: 120
            )
        case .model(let paths):
            return await IncrementalContextMaintenanceCoordinator.runFileBlurbLane(
                projectRoot: projectRoot, visiblePaths: paths
            )
        case .walk:
            return await IncrementalContextMaintenanceCoordinator.runFileBlurbLane(
                projectRoot: projectRoot, visiblePaths: [], background: true
            )
        }
    }
}

private enum FileTreeBackgroundRetryPolicy {
    private static let initialDelaySeconds = 30
    private static let maximumAttempt = 5

    static func delaySeconds(for attempt: Int) -> Int {
        initialDelaySeconds * (1 << min(max(attempt, 0), maximumAttempt))
    }
}

struct FileTreeChangedPathIndex {
    private let rootChanged: Bool
    private let exactPaths: Set<String>
    private let ancestors: Set<String>

    init(absolutePaths: Set<String>, projectRoot: String) {
        guard !absolutePaths.isEmpty else {
            rootChanged = false
            exactPaths = []
            ancestors = []
            return
        }
        // FSEvents reports physical paths such as /private/tmp while a
        // workspace can be opened through /tmp or another symlink.
        let rootSpellings = FileTreePath.rootSpellings(for: projectRoot)
        rootChanged = absolutePaths.contains { path in
            rootSpellings.contains((path as NSString).standardizingPath)
        }
        exactPaths = Set(absolutePaths.compactMap { absolutePath -> String? in
            let path = (absolutePath as NSString).standardizingPath
            return rootSpellings.lazy.compactMap { FileTreePath.relative(path, to: $0) }.first
        })
        var parentPaths: Set<String> = []
        for path in exactPaths {
            var parent = ""
            for component in path.split(separator: "/").dropLast() {
                parent = parent.isEmpty ? String(component) : "\(parent)/\(component)"
                parentPaths.insert(parent)
            }
        }
        ancestors = parentPaths
    }

    var isEmpty: Bool { !rootChanged && exactPaths.isEmpty }

    func affects(_ path: String) -> Bool {
        if rootChanged { return true }
        if exactPaths.contains(path) || ancestors.contains(path) { return true }
        var parent = ""
        for component in path.split(separator: "/").dropLast() {
            parent = parent.isEmpty ? String(component) : "\(parent)/\(component)"
            if exactPaths.contains(parent) { return true }
        }
        return false
    }
}

@MainActor
final class FileTreeBlurbCache: ObservableObject {
    private var records: [String: FileTreeBlurbRecord] = [:]
    @Published private(set) var visibleRecordsRevision = 0
    private var projectRoot: String?
    private var settingsSequence: Int?
    private var processedRequests: Set<String> = []
    private var visibleModelTask: Task<Void, Never>?
    private var visibleModelTaskID: UUID?
    private var visibleModelPaths: Set<String> = []
    private var pendingVisibleModelPaths: [FileTreeBlurbRequest] = []
    private var visibleRecordKeys: Set<String> = []
    private var backgroundTask: Task<Void, Never>?
    private var backgroundTaskID: UUID?
    private var backgroundAwaitingViewport = false
    private var firstBackgroundPassScheduled = false
    private var backgroundRetryAttempt = 0
    private var backgroundRetryDeferredForVisible = false
    private var backgroundRetryNotBefore: Date?
    /// The walk ran to its end, well or not. New settings or the next scheduled
    /// recheck make it due again; a save or scrolling doesn't.
    private var walkEnded = false
    /// This cache got every page of the walk and no file changed since, so it
    /// holds every caption.
    private var walkComplete = true
    /// A page of this walk has arrived, so later pages continue our own walk.
    private var walkPaged = false
    /// The first change whose quiet time isn't over, and the latest one.
    private var firstChange: ContinuousClock.Instant?
    private var lastChange = ContinuousClock.now
    private let quietTime: Duration
    private let longestWait: Duration
    private let startRun: @Sendable (FileTreeCaptionRun, String) async -> String?

    init(
        quietTime: Duration = .seconds(3),
        longestWait: Duration = .seconds(30),
        startRun: @escaping @Sendable (FileTreeCaptionRun, String) async -> String? = {
            await FileTreeCaptionRun.start($0, projectRoot: $1)
        }
    ) {
        self.quietTime = quietTime
        self.longestWait = longestWait
        self.startRun = startRun
    }

    func record(for relativePath: String, kind: String) -> FileTreeBlurbRecord? {
        _ = visibleRecordsRevision
        return records["\(kind):\(relativePath)"]
    }

    func refresh(
        projectRoot: String?,
        visible: [FileTreeBlurbRequest],
        changedAbsolutePaths: Set<String> = [],
        forceVisibleRefresh: Bool = false,
        settingsSequence: Int
    ) async -> Bool {
        guard let projectRoot else {
            clearProjectState()
            return true
        }
        updateProjectIdentity(projectRoot, settingsSequence: settingsSequence)
        let changedPathIndex = FileTreeChangedPathIndex(
            absolutePaths: changedAbsolutePaths,
            projectRoot: projectRoot
        )
        invalidateChangedPaths(changedPathIndex)
        if forceVisibleRefresh, walkEnded { restartWalk() }
        let alreadyShown = visibleRecordKeys
        visibleRecordKeys = Set(visible.map { "\($0.kind):\($0.path)" })
        // Project opening precedes SwiftUI's first viewport report. Keep the
        // first model slot free for rows the person can actually see.
        if backgroundAwaitingViewport, !visible.isEmpty { cancelBackgroundCoverage() }
        if walkEnded, walkComplete { return true }
        func unread() -> [FileTreeBlurbRequest] {
            visible.filter { row in
                let key = "\(row.kind):\(row.path)"
                return forceVisibleRefresh || (records[key] == nil && !processedRequests.contains(key))
            }
        }
        if let firstChange {
            // Rows that just came into view don't wait for the changes to pause.
            let arrived = unread().filter { !alreadyShown.contains("\($0.kind):\($0.path)") }
            guard await refreshRepositoryCaptions(projectRoot: projectRoot, requests: arrived) else { return false }
            try? await Task.sleep(until: min(lastChange + quietTime, firstChange + longestWait), clock: .continuous)
            guard !Task.isCancelled else { return false }
            self.firstChange = nil
        }
        let requests = unread()
        if walkEnded, requests.isEmpty { return true }
        guard await refreshRepositoryCaptions(projectRoot: projectRoot, requests: requests) else {
            return false
        }
        let modelGaps = visible.filter { records["\($0.kind):\($0.path)"] == nil }
        var wantsModel = !modelGaps.isEmpty
        if wantsModel {
            wantsModel = await Task.detached { FileBlurbSettings.load().enabled }.value
            guard !Task.isCancelled, self.projectRoot == projectRoot else { return false }
        }
        if !wantsModel {
            scheduleBackgroundCoverage(projectRoot: projectRoot)
        } else {
            scheduleVisibleModelFill(projectRoot: projectRoot, requests: modelGaps)
        }
        return true
    }

    private func clearProjectState() {
        cancelVisibleModelFill()
        cancelBackgroundCoverage()
        self.projectRoot = nil
        firstChange = nil
        firstBackgroundPassScheduled = false
        backgroundRetryAttempt = 0
        backgroundRetryDeferredForVisible = false
        backgroundRetryNotBefore = nil
        processedRequests = []
        records = [:]
        visibleRecordKeys = []
        visibleRecordsRevision &+= 1
        FileBlurbStatus.set(nil)
    }

    private func updateProjectIdentity(_ root: String, settingsSequence: Int) {
        if projectRoot != root {
            cancelVisibleModelFill()
            cancelBackgroundCoverage()
            projectRoot = root
            firstChange = nil
            firstBackgroundPassScheduled = false
            backgroundRetryAttempt = 0
            backgroundRetryDeferredForVisible = false
            backgroundRetryNotBefore = nil
            processedRequests = []
            records = [:]
            visibleRecordsRevision &+= 1
            FileBlurbStatus.set(nil)
        }
        if self.settingsSequence != settingsSequence {
            cancelVisibleModelFill()
            cancelBackgroundCoverage()
            self.settingsSequence = settingsSequence
            firstBackgroundPassScheduled = false
            backgroundRetryAttempt = 0
            backgroundRetryDeferredForVisible = false
            backgroundRetryNotBefore = nil
        }
    }

    private func cancelVisibleModelFill() {
        visibleModelTask?.cancel()
        visibleModelTask = nil
        visibleModelTaskID = nil
        visibleModelPaths = []
        pendingVisibleModelPaths = []
    }

    private func cancelBackgroundCoverage() {
        backgroundTask?.cancel()
        backgroundTask = nil
        backgroundTaskID = nil
        backgroundAwaitingViewport = false
        backgroundRetryDeferredForVisible = false
        backgroundRetryNotBefore = nil
        restartWalk()
    }

    private func restartWalk() {
        walkEnded = false
        walkComplete = true
        walkPaged = false
    }

    private func invalidateChangedPaths(_ index: FileTreeChangedPathIndex) {
        guard !index.isEmpty else { return }
        lastChange = .now
        firstChange = firstChange ?? lastChange
        if walkEnded { walkComplete = false } else { cancelBackgroundCoverage() }
        if visibleModelPaths.contains(where: index.affects) {
            cancelVisibleModelFill()
        }
        processedRequests = Set(processedRequests.filter { key in
            guard let separator = key.firstIndex(of: ":") else { return true }
            return !index.affects(String(key[key.index(after: separator)...]))
        })
        var removedVisibleRecord = false
        let removedKeys = records.compactMap { key, record in
            index.affects(record.path) ? key : nil
        }
        for key in removedKeys {
            records.removeValue(forKey: key)
            removedVisibleRecord = removedVisibleRecord || visibleRecordKeys.contains(key)
        }
        if removedVisibleRecord { visibleRecordsRevision &+= 1 }
    }

    private func refreshRepositoryCaptions(
        projectRoot: String,
        requests: [FileTreeBlurbRequest]
    ) async -> Bool {
        // The one-shot pipeline performs the repository walk and metadata I/O.
        // Nothing in a hover or row render touches disk or starts a model call.
        // All rows go in one run, because each run costs seconds of Git starts.
        // The pipeline takes at most this many.
        let batchSize = 128
        for start in stride(from: 0, to: requests.count, by: batchSize) {
            guard !Task.isCancelled else { return false }
            let batch = Array(requests[start..<min(start + batchSize, requests.count)])
            let repoWork = Task.detached(priority: .utility) { [startRun] in
                await startRun(.repository(batch), projectRoot)
            }
            let output = await withTaskCancellationHandler {
                await repoWork.value
            } onCancel: {
                repoWork.cancel()
            }
            guard !Task.isCancelled, self.projectRoot == projectRoot else { return false }
            guard let output, let data = output.data(using: .utf8) else {
                fileTreeBlurbLogger.error("Repository caption pass returned no result")
                FileBlurbStatus.set("repository_unavailable")
                return false
            }
            let result: FileTreeBlurbRefreshResult
            do {
                result = try JSONDecoder().decode(FileTreeBlurbRefreshResult.self, from: data)
            } catch {
                fileTreeBlurbLogger.error("Repository caption result could not be decoded: \(error.localizedDescription)")
                FileBlurbStatus.set("repository_unavailable")
                return false
            }
            guard result.ok else {
                fileTreeBlurbLogger.error("Repository caption pass did not finish")
                FileBlurbStatus.set("repository_unavailable")
                return false
            }
            fileTreeBlurbLogger.notice("Loaded \(result.records.count) captions for \(batch.count) visible paths")
            for request in batch {
                records.removeValue(forKey: "\(request.kind):\(request.path)")
            }
            for record in result.records where !record.blurb.isEmpty {
                records["\(record.kind):\(record.path)"] = record
            }
            if batch.contains(where: { visibleRecordKeys.contains("\($0.kind):\($0.path)") }) {
                visibleRecordsRevision &+= 1
            }
            processedRequests.formUnion(batch.map { "\($0.kind):\($0.path)" })
        }
        return true
    }

    private func scheduleVisibleModelFill(projectRoot: String, requests: [FileTreeBlurbRequest]) {
        var seen: Set<String> = []
        let eligible = requests.filter { seen.insert("\($0.kind):\($0.path)").inserted }
        if visibleModelTask != nil {
            pendingVisibleModelPaths = Array(eligible.filter { !visibleModelPaths.contains($0.path) }.prefix(64))
            return
        }
        startVisibleModelFill(projectRoot: projectRoot, requests: eligible)
    }

    private func startVisibleModelFill(projectRoot: String, requests: [FileTreeBlurbRequest]) {
        guard !requests.isEmpty else {
            if !resumeDeferredBackgroundRetry(projectRoot: projectRoot) {
                scheduleBackgroundCoverage(projectRoot: projectRoot)
            }
            return
        }
        let paths = requests.map(\.path)
        visibleModelPaths = Set(paths)
        let taskID = UUID()
        visibleModelTaskID = taskID
        visibleModelTask = Task.detached(priority: .utility) { [weak self, startRun] in
            let output = await startRun(.model(paths), projectRoot)
            guard !Task.isCancelled else { return }
            await self?.applyVisibleModelFill(output, projectRoot: projectRoot, taskID: taskID)
        }
    }

    private func applyVisibleModelFill(_ output: String?, projectRoot: String, taskID: UUID) {
        guard visibleModelTaskID == taskID else { return }
        let completedPaths = visibleModelPaths
        visibleModelTask = nil
        visibleModelTaskID = nil
        visibleModelPaths = []
        guard self.projectRoot == projectRoot else { return }
        guard let output, let data = output.data(using: .utf8),
              let result = try? JSONDecoder().decode(FileTreeBlurbRefreshResult.self, from: data) else {
            pendingVisibleModelPaths = []
            FileBlurbStatus.set("generation_unavailable")
            if !resumeDeferredBackgroundRetry(projectRoot: projectRoot) {
                scheduleBackgroundCoverage(projectRoot: projectRoot)
            }
            return
        }
        guard result.ok else {
            if result.reason == "off" {
                pendingVisibleModelPaths = []
                FileBlurbStatus.set(nil)
                if !resumeDeferredBackgroundRetry(projectRoot: projectRoot) {
                    scheduleBackgroundCoverage(projectRoot: projectRoot)
                }
                return
            }
            pendingVisibleModelPaths = []
            FileBlurbStatus.set(result.reason ?? "generation_unavailable")
            if !resumeDeferredBackgroundRetry(projectRoot: projectRoot) {
                scheduleBackgroundCoverage(projectRoot: projectRoot)
            }
            return
        }
        for record in result.records where !record.blurb.isEmpty {
            records["\(record.kind):\(record.path)"] = record
        }
        if result.records.contains(where: { visibleRecordKeys.contains("\($0.kind):\($0.path)") }) {
            visibleRecordsRevision &+= 1
        }
        FileBlurbStatus.set(result.reason?.isEmpty == false ? result.reason : nil)
        if !pendingVisibleModelPaths.isEmpty {
            let next = pendingVisibleModelPaths
            pendingVisibleModelPaths = []
            startVisibleModelFill(projectRoot: projectRoot, requests: next.filter {
                !completedPaths.contains($0.path)
                    && records["\($0.kind):\($0.path)"] == nil
            })
        } else {
            if !resumeDeferredBackgroundRetry(projectRoot: projectRoot) {
                scheduleBackgroundCoverage(projectRoot: projectRoot)
            }
        }
    }

    @discardableResult
    private func resumeDeferredBackgroundRetry(projectRoot: String) -> Bool {
        guard backgroundRetryDeferredForVisible else { return false }
        backgroundRetryDeferredForVisible = false
        let remaining = max(0, backgroundRetryNotBefore?.timeIntervalSinceNow ?? 0)
        scheduleBackgroundCoverage(projectRoot: projectRoot, retryDelay: .seconds(remaining))
        return true
    }

    private func scheduleBackgroundCoverage(projectRoot: String, retryDelay: Duration? = nil) {
        guard backgroundTask == nil, !walkEnded, firstChange == nil else { return }
        guard visibleModelTask == nil else {
            if retryDelay != nil { backgroundRetryDeferredForVisible = true }
            return
        }
        backgroundRetryDeferredForVisible = false
        let taskID = UUID()
        let waitForViewport = !firstBackgroundPassScheduled
        firstBackgroundPassScheduled = true
        backgroundTaskID = taskID
        backgroundAwaitingViewport = waitForViewport
        backgroundTask = Task.detached(priority: .utility) { [weak self, startRun] in
            if let delay = retryDelay ?? (waitForViewport ? .seconds(2) : nil) {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            guard await self?.beginBackgroundCoverage(projectRoot: projectRoot, taskID: taskID) == true else {
                return
            }
            guard !Task.isCancelled else { return }
            let output = await startRun(.walk, projectRoot)
            guard !Task.isCancelled else { return }
            await self?.applyBackgroundCoverage(output, projectRoot: projectRoot, taskID: taskID)
        }
    }

    private func beginBackgroundCoverage(projectRoot: String, taskID: UUID) -> Bool {
        guard self.projectRoot == projectRoot, backgroundTaskID == taskID else { return false }
        guard visibleModelTask == nil else {
            backgroundTask = nil
            backgroundTaskID = nil
            backgroundAwaitingViewport = false
            backgroundRetryDeferredForVisible = true
            return false
        }
        backgroundAwaitingViewport = false
        return true
    }

    private func applyBackgroundCoverage(_ output: String?, projectRoot: String, taskID: UUID) {
        guard backgroundTaskID == taskID else { return }
        defer {
            backgroundTask = nil
            backgroundTaskID = nil
        }
        guard self.projectRoot == projectRoot else { return }
        guard let output, let data = output.data(using: .utf8),
              let result = try? JSONDecoder().decode(FileTreeBlurbRefreshResult.self, from: data) else {
            walkEnded = true
            walkComplete = false
            FileBlurbStatus.set("generation_unavailable")
            return
        }
        guard result.ok else {
            walkEnded = true
            walkComplete = false
            FileBlurbStatus.set(result.reason ?? "generation_unavailable")
            return
        }
        for record in result.records where !record.blurb.isEmpty {
            records["\(record.kind):\(record.path)"] = record
        }
        if result.records.contains(where: { visibleRecordKeys.contains("\($0.kind):\($0.path)") }) {
            visibleRecordsRevision &+= 1
        }
        FileBlurbStatus.set(result.reason?.isEmpty == false ? result.reason : nil)
        if result.resumed == true, !walkPaged { walkComplete = false }
        walkPaged = true
        if result.retryPending == true {
            let delay = FileTreeBackgroundRetryPolicy.delaySeconds(for: backgroundRetryAttempt)
            backgroundRetryAttempt = min(backgroundRetryAttempt + 1, 5)
            backgroundRetryNotBefore = Date().addingTimeInterval(TimeInterval(delay))
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, self.projectRoot == projectRoot else { return }
                self.scheduleBackgroundCoverage(projectRoot: projectRoot, retryDelay: .seconds(delay))
            }
        } else if result.moreWork == true {
            backgroundRetryAttempt = 0
            backgroundRetryNotBefore = nil
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, self.projectRoot == projectRoot else { return }
                self.scheduleBackgroundCoverage(projectRoot: projectRoot)
            }
        } else {
            walkEnded = true
            backgroundRetryAttempt = 0
            backgroundRetryNotBefore = nil
        }
    }
}

@MainActor
enum FileBlurbStatus {
    private(set) static var reason: String?

    static func set(_ value: String?) {
        guard reason != value else { return }
        reason = value
        NotificationCenter.default.post(name: .fileBlurbGenerationStatusChanged, object: nil)
    }
}
