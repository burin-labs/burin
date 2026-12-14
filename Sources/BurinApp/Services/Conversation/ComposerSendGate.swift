//
//  ComposerSendGate.swift
//  BurinApp
//
//  Whether the composer has a sendable draft. Stop is a separate control and
//  stays available while a turn is running.
//

import BurinCore

enum ComposerSendGate {
    static func canEditInput(isProcessing: Bool, canSteerActiveRun: Bool) -> Bool {
        !isProcessing || canSteerActiveRun
    }

    static func canSend(
        isProcessing: Bool,
        hasDraft: Bool,
        readinessHasEvaluated: Bool,
        readinessBlocks: Bool
    ) -> Bool {
        if !isProcessing && readinessHasEvaluated && readinessBlocks { return false }
        return hasDraft
    }

    static func readinessBlocksSend(
        hasEvaluated: Bool,
        report: ReadinessReport
    ) -> Bool {
        hasEvaluated && !report.isReady
    }
}
