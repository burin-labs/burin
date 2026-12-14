//
//  Strings+Prototype.swift
//  BurinCompanion
//

import Foundation

extension L10n {
    enum Prototype {
        static let title = String(localized: "Prototype")
        static let clearCorrections = String(localized: "Clear corrections")
        static let startOver = String(localized: "Start over")
        static let revise = String(localized: "Revise")
        static let reviseHint = String(localized: "Draw corrections on the prototype and send them to the agent")
        static let agentUpdating = String(localized: "The agent is updating this")
        static let waitingForAgent = String(localized: "Waiting for the agent")
        static let agentBuilding = String(localized: "The agent is building this prototype")
        static let loading = String(localized: "Loading prototype")
        static let drawHint = String(localized: "Draw on the prototype to mark what should change")
        static let notePlaceholder = String(localized: "Describe the change (optional)")
        static let sendCorrections = String(localized: "Send corrections")

        static func updated(_ relative: String) -> String {
            String(localized: "Updated \(relative)")
        }
    }
}
