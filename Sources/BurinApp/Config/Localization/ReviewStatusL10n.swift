import Foundation
import BurinCore

extension AgentMemoryStatus {
    var displayLabel: String {
        switch self {
        case .pending: return String(localized: "Not kept yet")
        case .accepted: return String(localized: "Kept")
        case .rejected: return String(localized: "Not kept")
        }
    }
}

extension HumanHypothesisStatus {
    var displayLabel: String {
        switch self {
        case .active: return String(localized: "Active")
        case .verifying: return String(localized: "Verifying")
        case .confirmed: return String(localized: "Confirmed")
        case .disproven: return String(localized: "Disproven")
        case .stale: return String(localized: "Stale")
        case .archived: return String(localized: "Archived")
        }
    }
}
