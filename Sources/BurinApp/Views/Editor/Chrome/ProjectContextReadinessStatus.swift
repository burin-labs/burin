import Foundation
import BurinCore

enum ProjectContextReadinessStatus: Equatable {
    case hidden
    case analyzeNeeded
    case refreshNeeded
    case incomplete

    var isVisible: Bool {
        self != .hidden
    }

    var title: String {
        switch self {
        case .hidden:
            return ""
        case .analyzeNeeded:
            return String(localized: "Analyze conventions")
        case .refreshNeeded:
            return String(localized: "Refresh conventions")
        case .incomplete:
            return String(localized: "Conventions incomplete")
        }
    }

    var systemImageName: String {
        switch self {
        case .hidden:
            return "sparkles"
        case .incomplete:
            return "exclamationmark.triangle.fill"
        case .analyzeNeeded, .refreshNeeded:
            return "sparkles"
        }
    }

    var help: String {
        switch self {
        case .hidden:
            return ""
        case .analyzeNeeded:
            return "Review the estimated cost and optionally analyze project conventions"
        case .refreshNeeded:
            return "Existing convention digests are stale; review the estimate and refresh them"
        case .incomplete:
            return "Some convention analysis is incomplete; review the estimate and retry analysis"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .hidden:
            return ""
        case .incomplete:
            return String(localized: "Codebase convention analysis incomplete")
        case .analyzeNeeded, .refreshNeeded:
            return String(localized: "Analyze codebase conventions")
        }
    }

    var accessibilityHint: String {
        switch self {
        case .hidden:
            return ""
        case .incomplete:
            return String(localized: "Opens a consent prompt before retrying convention analysis")
        case .analyzeNeeded, .refreshNeeded:
            return String(localized: "Opens a consent prompt before analyzing project conventions")
        }
    }

    static func resolve(
        intake: ProjectIntakeStatus,
        hasEstimate: Bool
    ) -> ProjectContextReadinessStatus {
        guard hasEstimate, intake.shouldAttemptEnrichment else {
            return .hidden
        }
        if intake.hasEnrichmentGaps {
            return .incomplete
        }
        if intake.skillsExist && !intake.skillsReady {
            return .refreshNeeded
        }
        return .analyzeNeeded
    }
}
