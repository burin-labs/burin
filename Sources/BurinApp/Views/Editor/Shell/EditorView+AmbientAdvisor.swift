//
//  EditorView+AmbientAdvisor.swift
//  BurinApp
//

import SwiftUI
import BurinCore

extension EditorView {
    var ambientAdvisorLayer: some View {
        Observing(ambientAdvisor) { advisor in
            AmbientAdvisorLayer(controller: advisor) { action in
                handleAmbientAdvisorAction(action)
            }
            .allowsHitTesting(advisor.currentTip != nil)
        }
    }

    func refreshAmbientAdvisor(now: Date = Date()) {
        ambientAdvisorRefreshTask?.cancel()
        let agentIsProcessing = conversation.runtimeState.isProcessing
        if !ambientAdvisor.isEnabled || agentIsProcessing {
            ambientAdvisor.evaluate(signals: [], agentIsProcessing: agentIsProcessing, now: now)
            return
        }
        guard let root = fileSystem.rootPath else {
            evaluateAmbientAdvisor(readiness: nil, now: now)
            return
        }
        let scanResult = RepoScanner.shared.scanResult
        // Readiness reads the dates of the project's files, so it is captured in the background.
        ambientAdvisorRefreshTask = Task {
            let readiness = await Task.detached(priority: .utility) {
                ProjectContextReadiness.capture(projectRoot: root, scanResult: scanResult)
            }.value
            guard !Task.isCancelled, fileSystem.rootPath == root else { return }
            evaluateAmbientAdvisor(readiness: readiness, now: now)
        }
    }

    func noteAmbientAdvisorUserActivity(now: Date = Date()) {
        ambientAdvisor.noteUserActivity(now: now)
        ambientAdvisorQuietRefreshTask?.cancel()
        ambientAdvisorQuietRefreshTask = Task { @MainActor in
            let quietPeriodSeconds = Int64(AmbientAdvisorConfig.default.userActivityQuietPeriodSeconds.rounded(.up))
            try? await Task.sleep(for: .seconds(quietPeriodSeconds))
            guard !Task.isCancelled else { return }
            refreshAmbientAdvisor()
        }
    }

    private func evaluateAmbientAdvisor(readiness: ProjectContextReadiness?, now: Date) {
        ambientAdvisor.evaluate(
            signals: AmbientAdvisorSignals.make(
                contextReadiness: readiness,
                diagnosticErrorCount: diagnosticsManager.errorCount,
                diagnosticWarningCount: diagnosticsManager.warningCount,
                activeFilePath: selectedFilePath
            ),
            agentIsProcessing: conversation.runtimeState.isProcessing,
            now: now
        )
    }

    private func handleAmbientAdvisorAction(_ action: AmbientAdvisorTipAction) {
        switch action {
        case .openContextWorkbench:
            if fileSystem.rootPath != nil {
                showAgentContextWorkbench = true
            }
        case .openProblemsPanel:
            showTerminal = true
            bottomPanelTab = .problems
        }
    }
}
