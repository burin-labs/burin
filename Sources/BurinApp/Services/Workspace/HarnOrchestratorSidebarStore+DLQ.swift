//
//  HarnOrchestratorSidebarStore+DLQ.swift
//  burin
//
//  DLQ inspection actions: replay (single, accepting drift, bulk), purge,
//  export-as-fixture, and the stranded-envelope catch-up command. All ops
//  call back into `refresh()` so the sidebar reflects post-action state.
//

import BurinCore
import Foundation

extension HarnOrchestratorSidebarStore {
    func replay(entry: HarnDlqEntry) async {
        await replay(eventID: entry.eventId)
    }

    func replay(run: HarnDispatchRun) async {
        await replay(eventID: run.eventId)
    }

    func discard(entry: HarnDlqEntry) async {
        guard let projectRoot else { return }
        guard let binaryPath = binaryResolver(projectRoot) else {
            runtimeState = .unavailable(message: noHarnMessage(in: projectRoot))
            return
        }

        let environment = environmentProvider(projectRoot)
        let outputMode = await ensureCLIOutputMode(
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        )

        guard let result = await runDiscard(
            entryID: entry.id,
            mode: outputMode,
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        ) else {
            return
        }

        guard result.exitCode == 0 else {
            lastError = result.output.isEmpty ? String(localized: "Failed to drop DLQ entry.") : result.output
            return
        }

        lastError = nil
        dlqMultiSelection.remove(entry.id)
        await refresh()
    }

    /// Replay an entry while annotating that the user has already accepted
    /// any input drift (e.g. they edited a file referenced in the payload).
    /// The replay command does not carry drift metadata, so this records the
    /// user's explicit acceptance in the UI notification path.
    func replayAcceptingDrift(entry: HarnDlqEntry) async {
        await replay(eventID: entry.eventId)
        if lastError == nil {
            notificationManager.addNotification(
                .info(
                    "Replayed \(entry.triggerId) accepting input drift",
                    detail: "Event \(entry.eventId) was replayed even though referenced inputs may have changed since it was first dispatched."
                )
            )
        }
    }

    /// Replay every entry in the user's bulk selection sequentially. Sequential
    /// dispatch respects the orchestrator's per-trigger rate-limit and cost
    /// budgets instead of creating bursty replay traffic.
    /// Bulk actions intentionally scope to the currently-filtered list so
    /// the user cannot accidentally replay or drop entries that are hidden
    /// from view by the filter bar.
    @discardableResult
    func replaySelectedDlqEntries() async -> HarnDlqBulkOutcome {
        let targets = filteredDlqEntries.filter { dlqMultiSelection.contains($0.id) }
        return await replayMany(entries: targets)
    }

    @discardableResult
    func replayMany(entries: [HarnDlqEntry]) async -> HarnDlqBulkOutcome {
        var succeeded = 0
        var failed: [(id: String, error: String)] = []
        for entry in entries {
            await replay(eventID: entry.eventId)
            if let error = lastError {
                failed.append((entry.id, error))
            } else {
                succeeded += 1
            }
        }
        if failed.isEmpty {
            lastError = nil
        }
        dlqMultiSelection.subtract(entries.map(\.id))
        return HarnDlqBulkOutcome(succeeded: succeeded, failed: failed)
    }

    @discardableResult
    func purgeSelectedDlqEntries() async -> HarnDlqBulkOutcome {
        let targets = filteredDlqEntries.filter { dlqMultiSelection.contains($0.id) }
        return await purgeMany(entries: targets)
    }

    @discardableResult
    func purgeMany(entries: [HarnDlqEntry]) async -> HarnDlqBulkOutcome {
        guard let projectRoot else { return HarnDlqBulkOutcome(succeeded: 0, failed: []) }
        guard let binaryPath = binaryResolver(projectRoot) else {
            let message = noHarnMessage(in: projectRoot)
            return HarnDlqBulkOutcome(succeeded: 0, failed: entries.map { ($0.id, message) })
        }
        let environment = environmentProvider(projectRoot)
        let outputMode = await ensureCLIOutputMode(
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        )

        var succeeded = 0
        var failed: [(id: String, error: String)] = []
        for entry in entries {
            guard let result = await runDiscard(
                entryID: entry.id,
                mode: outputMode,
                binaryPath: binaryPath,
                projectRoot: projectRoot,
                environment: environment
            ) else {
                failed.append((entry.id, String(localized: "Failed to invoke Harn.")))
                continue
            }

            if result.exitCode == 0 {
                succeeded += 1
                dlqMultiSelection.remove(entry.id)
            } else {
                let message = result.output.isEmpty ? String(localized: "Failed to drop DLQ entry.") : result.output
                failed.append((entry.id, message))
            }
        }
        await refresh()
        return HarnDlqBulkOutcome(succeeded: succeeded, failed: failed)
    }

    /// Persists a DLQ payload as a Harn conformance fixture. The output path
    /// is intentionally inside the workspace's `conformance/tests/` directory
    /// so it shows up in the file tree and is easy to commit.
    @discardableResult
    func exportAsFixture(entry: HarnDlqEntry) -> Result<String, Error> {
        guard let projectRoot else {
            return .failure(HarnDlqExportError.noProjectRoot)
        }
        let directory = (projectRoot as NSString).appendingPathComponent("conformance/tests")
        let timestamp = HarnDlqFixtureFormatter.filenameTimestamp(for: Date())
        let fileName = "from_dlq_\(timestamp).harn"
        let path = (directory as NSString).appendingPathComponent(fileName)
        let contents = HarnDlqFixtureFormatter.render(entry: entry)
        do {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true
            )
            try contents.write(toFile: path, atomically: true, encoding: .utf8)
            notificationManager.addNotification(
                .success(
                    "Saved DLQ fixture",
                    detail: "Wrote conformance/tests/\(fileName)"
                )
            )
            return .success(path)
        } catch {
            return .failure(error)
        }
    }

    func runDiscard(
        entryID: String,
        mode: HarnCLIOutputMode,
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnSidebarCommandResult? {
        let arguments: [String]
        switch mode {
        case .legacy:
            arguments = [
                "orchestrator", "dlq", "--discard", entryID,
                "--config", manifestPath(projectRoot: projectRoot),
                "--state-dir", stateDirectory(projectRoot: projectRoot)
            ]
        case .json, .unresolved:
            arguments = [
                "orchestrator", "dlq", "--json", "--discard", entryID,
                "--config", manifestPath(projectRoot: projectRoot),
                "--state-dir", stateDirectory(projectRoot: projectRoot)
            ]
        }
        return await commandRunner(binaryPath, arguments, projectRoot, environment)
    }

    func evaluateDlqSpike() {
        guard let alert = dlqSpikeDetector.evaluate(entries: dlqEntries) else { return }
        if let last = dlqSpikeAlertedAt, Date().timeIntervalSince(last) < dlqSpikeDetector.windowSeconds {
            return
        }
        dlqSpikeAlertedAt = alert.detectedAt
        notificationManager.addNotification(
            .warning(
                alert.headline,
                detail: "Open the DLQ tab to inspect failures or replay."
            )
        )
    }

    func catchUpStrandedEnvelopes(minimumAge: String = "0s", dryRun: Bool = false) async {
        guard let projectRoot else { return }
        guard let binaryPath = binaryResolver(projectRoot) else {
            runtimeState = .unavailable(message: noHarnMessage(in: projectRoot))
            return
        }

        var arguments = [
            "orchestrator", "recover",
            "--config", manifestPath(projectRoot: projectRoot),
            "--state-dir", stateDirectory(projectRoot: projectRoot),
            "--envelope-age", minimumAge
        ]
        arguments.append(dryRun ? "--dry-run" : "--yes")

        let environment = environmentProvider(projectRoot)
        let result = await commandRunner(binaryPath, arguments, projectRoot, environment)
        guard result.exitCode == 0 else {
            lastError = result.output.isEmpty ? String(localized: "Failed to catch up stranded workflow events.") : result.output
            return
        }

        lastError = nil
        await refresh()
    }
}
