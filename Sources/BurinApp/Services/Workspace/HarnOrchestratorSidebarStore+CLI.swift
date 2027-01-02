//
//  HarnOrchestratorSidebarStore+CLI.swift
//  burin
//
//  Per-command loaders that invoke
//  `harn orchestrator {inspect|dlq|queue|replay}` and return decoded payloads.
//

import BurinCore
import Foundation

extension HarnOrchestratorSidebarStore {
    func loadInspectResult(
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnSidebarInspectResult? {
        let arguments = [
            "orchestrator", "inspect", "--json",
            "--config", manifestPath(projectRoot: projectRoot),
            "--state-dir", stateDirectory(projectRoot: projectRoot)
        ]

        let result = await commandRunner(binaryPath, arguments, projectRoot, environment)
        guard result.exitCode == 0 else {
            let message = result.output.isEmpty ? String(localized: "Failed to inspect local orchestrator.") : result.output
            resetUnavailableState(message: message, clearError: false)
            harnSidebarLogger.error("Inspect command failed: \(message, privacy: .public)")
            return nil
        }

        do {
            return try Self.parseJSONInspectOutput(result.output)
        } catch {
            let message = String(localized: "Failed to decode orchestrator inspect output: \(error.localizedDescription)")
            runtimeState = .unavailable(message: message)
            lastError = message
            harnSidebarLogger.error("\(message, privacy: .public)")
            return nil
        }
    }

    func loadDLQResult(
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnSidebarDlqResult? {
        let arguments = [
            "orchestrator", "dlq", "--json", "--list",
            "--config", manifestPath(projectRoot: projectRoot),
            "--state-dir", stateDirectory(projectRoot: projectRoot)
        ]

        let result = await commandRunner(binaryPath, arguments, projectRoot, environment)
        guard result.exitCode == 0 else {
            let message = result.output.isEmpty
                ? String(localized: "Failed to inspect the dead-letter queue.")
                : result.output
            lastError = message
            dlqEntries = []
            selectedDlqEntryID = nil
            harnSidebarLogger.error("DLQ command failed: \(message, privacy: .public)")
            return nil
        }

        do {
            return try Self.parseJSONDLQOutput(result.output)
        } catch {
            let message = String(localized: "Failed to decode DLQ output: \(error.localizedDescription)")
            lastError = message
            dlqEntries = []
            selectedDlqEntryID = nil
            harnSidebarLogger.error("\(message, privacy: .public)")
            return nil
        }
    }

    func loadQueueResult(
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnSidebarQueueResult? {
        let arguments = [
            "orchestrator", "queue",
            "--config", manifestPath(projectRoot: projectRoot),
            "--state-dir", stateDirectory(projectRoot: projectRoot),
            "ls", "--json"
        ]

        let result = await commandRunner(binaryPath, arguments, projectRoot, environment)
        guard result.exitCode == 0 else {
            harnSidebarLogger.warning("Queue command failed: \(result.output, privacy: .public)")
            return nil
        }

        do {
            return try Self.parseJSONQueueOutput(result.output)
        } catch {
            harnSidebarLogger.warning(
                "Failed to decode queue output: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    func loadReplayResult(
        eventID: String,
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnSidebarReplayResult? {
        let arguments = [
            "orchestrator", "replay", eventID,
            "--json",
            "--config", manifestPath(projectRoot: projectRoot),
            "--state-dir", stateDirectory(projectRoot: projectRoot)
        ]

        let result = await commandRunner(binaryPath, arguments, projectRoot, environment)
        guard result.exitCode == 0 else {
            lastError = result.output.isEmpty ? String(localized: "Replay failed.") : result.output
            return nil
        }

        do {
            return try Self.parseJSONReplayOutput(result.output)
        } catch {
            let message = String(localized: "Failed to decode replay output: \(error.localizedDescription)")
            lastError = message
            harnSidebarLogger.error("\(message, privacy: .public)")
            return nil
        }
    }

    func manifestPath(projectRoot: String) -> String {
        (projectRoot as NSString).appendingPathComponent("harn.toml")
    }

    func stateDirectory(projectRoot: String) -> String {
        HarnVMBridge.runtimePaths(projectRoot: projectRoot)?
            .statePath("orchestrator")
            ?? (projectRoot as NSString).appendingPathComponent(".harn/orchestrator")
    }
}
