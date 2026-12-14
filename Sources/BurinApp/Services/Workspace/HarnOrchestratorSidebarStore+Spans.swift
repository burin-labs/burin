//
//  HarnOrchestratorSidebarStore+Spans.swift
//  burin
//
//  Public execution-evidence loading for the run inspector, plus the
//  per-trigger flow-control approximation pipeline.
//

import BurinCore
import Foundation

extension HarnOrchestratorSidebarStore {
    func ensureSpansLoaded(for run: HarnDispatchRun) async {
        switch spanStateByEventID[run.eventId] {
        case .loadingSpans:
            return
        case .loaded(let traceID) where evidenceByTraceID[traceID] != nil:
            return
        default:
            break
        }

        guard
            let traceID = run.traceID.nilIfDash,
            let runPath = run.runPath.nilIfDash
        else {
            spanStateByEventID[run.eventId] = .empty(
                message: "This Harn run did not publish an execution evidence locator."
            )
            return
        }

        await refreshSpans(
            for: traceID,
            runPath: runPath,
            eventID: run.eventId
        )
    }

    func refreshSpans(for traceID: String) async {
        guard
            let run = runs.first(where: { $0.traceID == traceID }),
            let runPath = run.runPath.nilIfDash
        else { return }
        await refreshSpans(for: traceID, runPath: runPath, eventID: nil)
    }

    func clearSpanCache() {
        evidenceByTraceID = [:]
        spanStateByEventID = [:]
        spanCacheGeneration += 1
    }

    func invalidateSpanCache(for run: HarnDispatchRun) {
        if let traceID = run.traceID {
            evidenceByTraceID.removeValue(forKey: traceID)
            for cachedRun in runs where cachedRun.traceID == traceID {
                spanStateByEventID[cachedRun.eventId] = .idle
            }
        }
        spanStateByEventID[run.eventId] = .idle
        spanCacheGeneration += 1
    }

    func isTerminalRun(_ run: HarnDispatchRun) -> Bool {
        let normalizedStatus = run.status.lowercased()
        if [
            "succeeded", "success", "ok", "completed",
            "failed", "error",
            "timeout", "timed_out",
            "cancelled", "canceled"
        ].contains(normalizedStatus) {
            return true
        }

        let normalizedKind = run.kind.lowercased()
        return normalizedKind == "dispatch_succeeded" || normalizedKind == "dispatch_failed"
    }

    func refreshSpans(
        for traceID: String,
        runPath: String,
        eventID: String?
    ) async {
        guard let projectRoot else { return }
        guard let binaryPath = binaryResolver(projectRoot) else {
            if let eventID {
                spanStateByEventID[eventID] = .failed(message: String(localized: "No Harn binary found."))
            }
            return
        }

        if let eventID {
            spanStateByEventID[eventID] = .loadingSpans(traceID: traceID)
        }

        guard let evidence = await loadRunEvidence(
            runPath: runPath,
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environmentProvider(projectRoot)
        ) else {
            if let eventID {
                spanStateByEventID[eventID] = .failed(message: String(localized: "Failed to load execution evidence."))
            }
            return
        }

        evidenceByTraceID[traceID] = evidence
        for cachedRun in runs where cachedRun.traceID == traceID {
            spanStateByEventID[cachedRun.eventId] = evidence.traceSpans.isEmpty
                ? .empty(message: String(localized: "No spans recorded for this run."))
                : .loaded(traceID: traceID)
        }
    }

    func loadRunEvidence(
        runPath: String,
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnExecutionEvidenceRecord? {
        let result = await commandRunner(
            binaryPath,
            ["runs", "view", runPath, "--json"],
            projectRoot,
            environment
        )
        guard result.exitCode == 0 else {
            harnSidebarLogger.error("Run evidence load failed: \(result.output, privacy: .public)")
            return nil
        }

        do {
            return try HarnRunView.decodeV1(Data(result.output.utf8)).evidence
        } catch {
            harnSidebarLogger.error(
                "Failed to decode public run evidence: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    func loadFlowControlApproximations(
        for triggers: [HarnTriggerSummary],
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> [String: HarnTriggerFlowControlApproximation] {
        guard !triggers.isEmpty else { return [:] }

        let eventLogPath = (stateDirectory(projectRoot: projectRoot) as NSString)
            .appendingPathComponent("events.sqlite")
        guard fileExists(eventLogPath) else { return [:] }

        guard let sqliteBinary = sqliteBinaryResolver() else {
            harnSidebarLogger.warning("sqlite3 not found; skipping flow-control approximation")
            return [:]
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let windowSeconds = 60
        let minOccurredAtMs = nowMs - Int64(windowSeconds * 1000)
        let query = Self.flowControlApproximationQuery(
            minOccurredAtMs: minOccurredAtMs,
            nowMs: nowMs,
            windowSeconds: windowSeconds
        )

        let sqliteResult = await commandRunner(
            sqliteBinary,
            ["-readonly", eventLogPath, query],
            projectRoot,
            environment
        )
        guard sqliteResult.exitCode == 0 else {
            harnSidebarLogger.warning(
                "Failed to query trigger event log for flow-control approximation: \(sqliteResult.output, privacy: .public)"
            )
            return [:]
        }

        let rawEventJSON = sqliteResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawEventJSON.isEmpty, rawEventJSON != "null" else { return [:] }

        guard let scriptURL = Self.flowControlApproximationScriptURL() else {
            harnSidebarLogger.warning("Flow-control approximation script resource not found")
            return [:]
        }

        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: temporaryDirectory,
                withIntermediateDirectories: true
            )
            defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

            let inputURL = temporaryDirectory.appendingPathComponent("flow-control-events.json")
            try rawEventJSON.write(to: inputURL, atomically: true, encoding: .utf8)

            let scriptResult = await commandRunner(
                binaryPath,
                ["run", scriptURL.path, "--", inputURL.path],
                projectRoot,
                environment
            )
            guard scriptResult.exitCode == 0 else {
                harnSidebarLogger.warning(
                    "Flow-control approximation script failed: \(scriptResult.output, privacy: .public)"
                )
                return [:]
            }

            let payload = try Self.decode(
                FlowControlApproximationJSONPayload.self,
                from: scriptResult.output
            )
            return payload.triggers.reduce(into: [:]) { partialResult, entry in
                partialResult[entry.key] = Self.flowControlApproximation(from: entry.value)
            }
        } catch {
            harnSidebarLogger.warning(
                "Failed to compute flow-control approximation: \(error.localizedDescription, privacy: .public)"
            )
            return [:]
        }
    }
}
