//
//  HarnOrchestratorSidebarStore+CLI.swift
//  burin
//
//  CLI output-mode negotiation (--json vs legacy text) plus the per-command
//  loaders that invoke `harn orchestrator {inspect|dlq|queue|replay}` and
//  return decoded payloads. Falls back to legacy parsing if the bundled
//  Harn predates `--json` support on a given subcommand.
//

import BurinCore
import Foundation

extension HarnOrchestratorSidebarStore {
    func ensureCLIOutputMode(
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnCLIOutputMode {
        if cliOutputMode != .unresolved {
            return cliOutputMode
        }

        let result = await commandRunner(binaryPath, ["version"], projectRoot, environment)
        guard result.exitCode == 0 else {
            harnSidebarLogger.warning("Failed to inspect harn version: \(result.output, privacy: .public)")
            cliOutputMode = .json(version: nil)
            return cliOutputMode
        }

        let version = HarnSemanticVersion.parse(from: result.output)
        if let version, version < minimumJSONCLIVersion {
            cliOutputMode = .legacy(version: version)
            emitLegacyFallbackWarning(version: version)
        } else {
            cliOutputMode = .json(version: version)
        }
        return cliOutputMode
    }

    func emitLegacyFallbackWarning(version: HarnSemanticVersion?, reason: String? = nil) {
        guard !didEmitLegacyFallbackWarning else { return }
        didEmitLegacyFallbackWarning = true

        let versionText = version?.text ?? "unknown"
        let message: String
        if let reason {
            message = "Harn \(versionText) rejected orchestrator --json (\(reason)); using legacy text parsing."
        } else {
            message = "Harn \(versionText) does not support orchestrator --json; using legacy text parsing."
        }
        harnSidebarLogger.warning("\(message, privacy: .public)")
        AppLogger.shared.warn("orchestrator_sidebar_legacy_fallback", data: [
            "version": versionText
        ])
        HarnLogStream.shared.append(
            source: .burinLogger("HarnSidebar"),
            level: .warn,
            message: message
        )
    }

    func downgradeToLegacyMode(from mode: HarnCLIOutputMode, reason: String? = nil) -> HarnCLIOutputMode {
        let version: HarnSemanticVersion?
        switch mode {
        case .json(let parsedVersion), .legacy(let parsedVersion):
            version = parsedVersion
        case .unresolved:
            version = nil
        }

        let legacyMode = HarnCLIOutputMode.legacy(version: version)
        cliOutputMode = legacyMode
        emitLegacyFallbackWarning(version: version, reason: reason)
        return legacyMode
    }

    func loadInspectResult(
        mode: HarnCLIOutputMode,
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnSidebarInspectResult? {
        let arguments: [String]
        switch mode {
        case .legacy:
            arguments = [
                "orchestrator", "inspect",
                "--config", manifestPath(projectRoot: projectRoot),
                "--state-dir", stateDirectory(projectRoot: projectRoot)
            ]
        case .json, .unresolved:
            arguments = [
                "orchestrator", "inspect", "--json",
                "--config", manifestPath(projectRoot: projectRoot),
                "--state-dir", stateDirectory(projectRoot: projectRoot)
            ]
        }

        let result = await commandRunner(binaryPath, arguments, projectRoot, environment)
        guard result.exitCode == 0 else {
            if case .json = mode, Self.isUnsupportedJSONError(result.output) {
                let legacyMode = downgradeToLegacyMode(
                    from: mode,
                    reason: "inspect failed with '\(result.output)'"
                )
                return await loadInspectResult(
                    mode: legacyMode,
                    binaryPath: binaryPath,
                    projectRoot: projectRoot,
                    environment: environment
                )
            }
            let message = result.output.isEmpty ? String(localized: "Failed to inspect local orchestrator.") : result.output
            resetUnavailableState(message: message, clearError: false)
            harnSidebarLogger.error("Inspect command failed: \(message, privacy: .public)")
            return nil
        }

        do {
            switch mode {
            case .legacy:
                return try Self.parseLegacyInspectOutput(result.output)
            case .json, .unresolved:
                return try Self.parseJSONInspectOutput(result.output)
            }
        } catch {
            let message = String(localized: "Failed to decode orchestrator inspect output: \(error.localizedDescription)")
            runtimeState = .unavailable(message: message)
            lastError = message
            harnSidebarLogger.error("\(message, privacy: .public)")
            return nil
        }
    }

    func loadDLQResult(
        mode: HarnCLIOutputMode,
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnSidebarDlqResult? {
        let arguments: [String]
        switch mode {
        case .legacy:
            arguments = [
                "orchestrator", "dlq",
                "--config", manifestPath(projectRoot: projectRoot),
                "--state-dir", stateDirectory(projectRoot: projectRoot)
            ]
        case .json, .unresolved:
            arguments = [
                "orchestrator", "dlq", "--json", "--list",
                "--config", manifestPath(projectRoot: projectRoot),
                "--state-dir", stateDirectory(projectRoot: projectRoot)
            ]
        }

        let result = await commandRunner(binaryPath, arguments, projectRoot, environment)
        guard result.exitCode == 0 else {
            if case .json = mode, Self.isUnsupportedJSONError(result.output) {
                let legacyMode = downgradeToLegacyMode(
                    from: mode,
                    reason: "dlq failed with '\(result.output)'"
                )
                return await loadDLQResult(
                    mode: legacyMode,
                    binaryPath: binaryPath,
                    projectRoot: projectRoot,
                    environment: environment
                )
            }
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
            switch mode {
            case .legacy:
                return try Self.parseLegacyDLQOutput(result.output)
            case .json, .unresolved:
                return try Self.parseJSONDLQOutput(result.output)
            }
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
        mode: HarnCLIOutputMode,
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> HarnSidebarReplayResult? {
        let arguments: [String]
        switch mode {
        case .legacy:
            arguments = [
                "orchestrator", "replay", eventID,
                "--config", manifestPath(projectRoot: projectRoot),
                "--state-dir", stateDirectory(projectRoot: projectRoot)
            ]
        case .json, .unresolved:
            arguments = [
                "orchestrator", "replay", eventID,
                "--json",
                "--config", manifestPath(projectRoot: projectRoot),
                "--state-dir", stateDirectory(projectRoot: projectRoot)
            ]
        }

        let result = await commandRunner(binaryPath, arguments, projectRoot, environment)
        guard result.exitCode == 0 else {
            if case .json = mode, Self.isUnsupportedJSONError(result.output) {
                let legacyMode = downgradeToLegacyMode(
                    from: mode,
                    reason: "replay failed with '\(result.output)'"
                )
                return await loadReplayResult(
                    eventID: eventID,
                    mode: legacyMode,
                    binaryPath: binaryPath,
                    projectRoot: projectRoot,
                    environment: environment
                )
            }
            lastError = result.output.isEmpty ? String(localized: "Replay failed.") : result.output
            return nil
        }

        do {
            switch mode {
            case .legacy:
                return try Self.parseLegacyReplayOutput(result.output)
            case .json, .unresolved:
                return try Self.parseJSONReplayOutput(result.output)
            }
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
