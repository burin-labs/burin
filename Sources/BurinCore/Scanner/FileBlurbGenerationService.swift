import Foundation

private struct FileBlurbMeteredUsage: Decodable {
    let provider: String
    let model: String
    let isLocal: Bool
    let inputTokens: Int
    let outputTokens: Int
    let costUSD: Double
    let accountingComplete: Bool

    enum CodingKeys: String, SnakeCaseCodingKey {
        case provider, model, isLocal, inputTokens, outputTokens, costUSD, accountingComplete
    }
}

private enum FileBlurbBudgetStatus: String {
    case disabled
    case reserved
    case exhausted
    case unavailable
}

private struct FileBlurbReservationState {
    let reservation: FileBlurbBudgetReservation?
    let status: FileBlurbBudgetStatus
}

/// A canceled caller can leave its Harn VM running long enough to write path
/// metadata. Keep one writer per project until that VM and its usage receipt
/// finish, then let the next queued caller inspect the current settings.
private actor FileBlurbProjectRunGate {
    static let shared = FileBlurbProjectRunGate()

    private var activeRoots: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func run(projectRoot: String, operation: @Sendable () async -> String?) async -> String? {
        if activeRoots.contains(projectRoot) {
            await withCheckedContinuation { continuation in
                waiters[projectRoot, default: []].append(continuation)
            }
        } else {
            activeRoots.insert(projectRoot)
        }
        defer { release(projectRoot) }
        return await operation()
    }

    private func release(_ projectRoot: String) {
        if var queue = waiters[projectRoot], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty {
                waiters.removeValue(forKey: projectRoot)
            } else {
                waiters[projectRoot] = queue
            }
            next.resume()
        } else {
            activeRoots.remove(projectRoot)
        }
    }
}

/// Runs the file-caption maintenance lane with a persisted spend reservation.
/// The Harn pipeline owns extraction and model text; this host owns the shared
/// settings file and usage database, both outside the Harn sandbox.
public enum FileBlurbGenerationService {
    private struct Report: Decodable {
        let attempted: Int
        let usage: FileBlurbMeteredUsage?
    }

    public static func run(projectRoot: String, visiblePaths: [String], background: Bool = false) async -> String? {
        await FileBlurbProjectRunGate.shared.run(projectRoot: projectRoot) {
            guard !Task.isCancelled else { return nil }
            return await runSerialized(projectRoot: projectRoot, visiblePaths: visiblePaths, background: background)
        }
    }

    private static func runSerialized(projectRoot: String, visiblePaths: [String], background: Bool) async -> String? {
        let settings = FileBlurbSettings.load()
        let requests = pathRequests(projectRoot: projectRoot, paths: Array(visiblePaths.prefix(settings.maxPathsPerPass)))
        guard !requests.isEmpty || background else { return "{\"ok\":true,\"records\":[]}" }

        let recorder = UsageRecorder.shared
        let budget = reserveBudget(settings: settings, projectRoot: projectRoot, recorder: recorder)
        let reservation = budget.reservation
        let startedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        let runner = LightweightPipelineRunner(
            projectRoot: projectRoot,
            spendingLimits: .init(maxCostUsd: reservation?.reservedUSD)
        )
        let output = try? await runner.run(
            pipeline: "infra/model-path-blurbs",
            input: .dict([
                "paths": .list(requests),
                "max_paths": .int(settings.maxPathsPerPass),
                "background": .bool(background),
                "repository_above": .bool(hasRepositoryAbove(projectRoot)),
                "settings": .dict([
                    "enabled": .bool(settings.enabled),
                    "model": .string(settings.model),
                    "daily_spend_cap_usd": .float(settings.dailySpendCapUSD)
                ]),
                "budget_status": .string(budget.status.rawValue)
            ]),
            timeout: 120
        )
        return finish(
            output: output,
            projectRoot: projectRoot,
            startedAtMs: startedAtMs,
            recorder: recorder,
            reservation: reservation
        )
    }

    private static func reserveBudget(
        settings: FileBlurbSettings,
        projectRoot: String,
        recorder: UsageRecorder
    ) -> FileBlurbReservationState {
        guard settings.enabled else {
            return FileBlurbReservationState(reservation: nil, status: .disabled)
        }
        do {
            let reservation = try recorder.reserveFileBlurbBudget(
                projectRoot: projectRoot,
                dailyCapUSD: settings.dailySpendCapUSD
            )
            return FileBlurbReservationState(
                reservation: reservation,
                status: reservation == nil ? .exhausted : .reserved
            )
        } catch {
            return FileBlurbReservationState(reservation: nil, status: .unavailable)
        }
    }

    private static func finish(
        output: String?,
        projectRoot: String,
        startedAtMs: Int64,
        recorder: UsageRecorder,
        reservation: FileBlurbBudgetReservation?
    ) -> String? {
        guard let output, let data = output.data(using: .utf8),
              let report = try? JSONDecoder().decode(Report.self, from: data) else {
            // The provider may have billed before a response disappeared.
            // An uncertain run keeps its reservation for the UTC day.
            return nil
        }
        if report.attempted == 0 {
            if let reservation { try? recorder.releaseFileBlurbBudget(reservation) }
            return output
        }
        guard let usage = report.usage, usage.costUSD.isFinite, usage.costUSD >= 0 else {
            return nil
        }
        let completedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        let record = UsageRecord(
            sessionId: "file-blurbs",
            projectRoot: projectRoot,
            provider: usage.provider,
            model: usage.model,
            startedAtMs: startedAtMs,
            completedAtMs: completedAtMs,
            firstTokenAtMs: nil,
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            costUsd: usage.costUSD,
            traceId: nil
        )
        do {
            if let reservation {
                try recorder.finishFileBlurbBudget(
                    reservation,
                    usage: record,
                    accountingComplete: usage.accountingComplete
                )
            } else {
                guard try Self.recordUnreservedLocalUsage(
                    record,
                    isLocal: usage.isLocal,
                    recorder: recorder
                ) else { return nil }
            }
        } catch {
            return nil
        }
        return output
    }

    static func recordUnreservedLocalUsage(
        _ usage: UsageRecord,
        isLocal: Bool,
        recorder: UsageRecorder
    ) throws -> Bool {
        guard isLocal, usage.costUsd == 0 else { return false }
        try recorder.record(usage)
        return true
    }

    /// Ignore rules of a repository above the folder apply in it too. The
    /// sandbox hides that repository, so the pipeline can't find out by itself.
    static func hasRepositoryAbove(_ projectRoot: String) -> Bool {
        var folder = URL(fileURLWithPath: projectRoot).resolvingSymlinksInPath()
        while folder.pathComponents.count > 1 {
            folder.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) { return true }
        }
        return false
    }

    private static func pathRequests(projectRoot: String, paths: [String]) -> [HarnValue] {
        paths.compactMap { path in
            guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
            var isDirectory: ObjCBool = false
            let absolute = (projectRoot as NSString).appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: absolute, isDirectory: &isDirectory) else { return nil }
            return .dict([
                "path": .string(path),
                "kind": .string(isDirectory.boolValue ? "dir" : "file")
            ])
        }
    }
}
