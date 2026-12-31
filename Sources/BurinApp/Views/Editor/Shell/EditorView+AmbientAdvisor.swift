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
        let agentIsProcessing = conversation.runtimeState.isProcessing
        if !ambientAdvisor.isEnabled || agentIsProcessing {
            ambientAdvisor.evaluate(signals: [], agentIsProcessing: agentIsProcessing, now: now)
            return
        }
        let signals = ambientAdvisorSignals()
        ambientAdvisor.evaluate(
            signals: signals,
            agentIsProcessing: agentIsProcessing,
            now: now
        )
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

    private func ambientAdvisorSignals() -> [AmbientAdvisorSignal] {
        guard ambientAdvisor.isEnabled else { return [] }
        let readiness = fileSystem.rootPath.map { root in
            ProjectContextReadiness.capture(
                projectRoot: root,
                scanResult: RepoScanner.shared.scanResult
            )
        }
        return AmbientAdvisorSignals.make(
            contextReadiness: readiness,
            diagnosticErrorCount: diagnosticsManager.errorCount,
            diagnosticWarningCount: diagnosticsManager.warningCount,
            activeFilePath: selectedFilePath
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
