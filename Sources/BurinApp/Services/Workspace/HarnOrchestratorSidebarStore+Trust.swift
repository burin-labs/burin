//
//  HarnOrchestratorSidebarStore+Trust.swift
//  burin
//
//  Trust-record + connector-recovery refresh paths. Trust records are
//  fetched via a bundled `trust_query.harn` helper and merged into the
//  sidebar list incrementally so the timeline survives across refreshes.
//

import BurinCore
import Foundation

extension HarnOrchestratorSidebarStore {
    /// Why there is no Harn to run in this folder.
    func noHarnMessage(in projectRoot: String) -> String {
        trustsFolder(projectRoot)
            ? String(localized: "No Harn binary found.") : ProjectPrograms.needsTrustMessage
    }

    /// Stops the orchestrator this window started once its folder is not
    /// trusted. It gets a moment to finish what it is doing.
    func stopIfTrustWasTakenAway(grace: TimeInterval = 5) {
        guard let (process, root) = startedOrchestrator, !trustsFolder(root) else { return }
        startedOrchestrator = nil
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    func refreshTrust() async {
        guard let projectRoot else { return }
        guard let binaryPath = binaryResolver(projectRoot) else {
            lastError = noHarnMessage(in: projectRoot)
            trustRecords = []
            selectedTrustRecordID = nil
            return
        }
        let environment = environmentProvider(projectRoot)
        await refreshTrust(
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        )
    }

    func refreshTrust(
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async {
        guard let records = await loadTrustRecords(
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        ) else {
            return
        }

        trustRecords = records
        reconcileSelection(selectedID: &selectedTrustRecordID, availableIDs: trustRecords.map(\.id))
    }

    func refreshConnectorRecovery(
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async {
        let result = await commandRunner(
            binaryPath,
            ["connect", "status", "--json"],
            projectRoot,
            environment
        )
        guard result.exitCode == 0 else {
            connectorRecoveryRows = []
            connectorRecoveryError = result.output.isEmpty ? String(localized: "Failed to inspect connector status.") : result.output
            return
        }

        do {
            let report = try HarnJsonEnvelopeDecoder.decode(HarnConnectStatusReport.self, from: result.output)
            connectorRecoveryRows = ConnectorRecoveryRenderer.rows(from: report)
            connectorRecoveryError = nil
        } catch {
            connectorRecoveryRows = []
            connectorRecoveryError = String(localized: "Failed to decode connector status: \(error.localizedDescription)")
        }
    }

    func loadTrustRecords(
        binaryPath: String,
        projectRoot: String,
        environment: [String: String]
    ) async -> [TrustRecordSummary]? {
        guard let helperScriptPath = trustQueryScriptPath() else {
            let message = String(localized: "Trust sidebar helper script is missing from the app bundle.")
            lastError = message
            trustRecords = []
            selectedTrustRecordID = nil
            harnSidebarLogger.error("\(message, privacy: .public)")
            return nil
        }

        let result = await commandRunner(
            binaryPath,
            trustQueryArguments(helperScriptPath: helperScriptPath, since: trustRecords.last?.timestamp),
            projectRoot,
            environment
        )
        guard result.exitCode == 0 else {
            let message = result.output.isEmpty
                ? String(localized: "Failed to query trust records.")
                : result.output
            lastError = message
            trustRecords = []
            selectedTrustRecordID = nil
            harnSidebarLogger.error("Trust query command failed: \(message, privacy: .public)")
            return nil
        }

        do {
            let records = try Self.parseTrustRecordsOutput(result.output)
            return mergeTrustRecords(records)
        } catch {
            let message = String(localized: "Failed to decode trust record output: \(error.localizedDescription)")
            lastError = message
            trustRecords = []
            selectedTrustRecordID = nil
            harnSidebarLogger.error("\(message, privacy: .public)")
            return nil
        }
    }

    func trustQueryScriptPath() -> String? {
        guard let resourceURL = BurinAppResources.bundle.resourceURL else { return nil }
        let path = resourceURL.appendingPathComponent("harn-scripts/trust_query.harn").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    func trustQueryArguments(helperScriptPath: String, since: String?) -> [String] {
        guard let since, !since.isEmpty else {
            return ["run", helperScriptPath]
        }
        return ["run", helperScriptPath, "--", since]
    }

    func mergeTrustRecords(_ fetchedRecords: [TrustRecordSummary]) -> [TrustRecordSummary] {
        guard !trustRecords.isEmpty else {
            return TrustRecordSummary.latest(fetchedRecords, limit: trustRecordDisplayLimit)
        }

        var mergedByID = Dictionary(uniqueKeysWithValues: trustRecords.map { ($0.id, $0) })
        for record in fetchedRecords {
            mergedByID[record.id] = record
        }
        return TrustRecordSummary.latest(Array(mergedByID.values), limit: trustRecordDisplayLimit)
    }
}
