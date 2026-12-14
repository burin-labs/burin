//
//  Strings+Conversation.swift
//  BurinCompanion
//

import Foundation

extension L10n {
    enum Conversation {
        static let title = String(localized: "Conversation")
        static let idle = String(localized: "Idle")
        static let working = String(localized: "Working")
        static let stop = String(localized: "Stop")
        static let agentIsAsking = String(localized: "The agent is asking")
        static let answerPlaceholder = String(localized: "Answer")
        static let sendAnswer = String(localized: "Send answer")
        static let messagePlaceholder = String(localized: "Message the agent")
        static let steerPlaceholder = String(localized: "Steer the agent")
        static let sendMessage = String(localized: "Send message")
        static let tool = String(localized: "Tool")

        static func reconnecting(_ host: String) -> String {
            String(localized: "Reconnecting to \(host)…")
        }
        static func toolFailed(_ name: String) -> String {
            String(localized: "\(name) failed")
        }
        static func toolRunning(_ name: String) -> String {
            String(localized: "\(name)…")
        }
        static func seconds(_ seconds: Int) -> String {
            String(localized: "\(seconds)s")
        }
        static func minutes(_ minutes: Int, _ seconds: Int) -> String {
            String(localized: "\(minutes)m \(seconds)s")
        }
        static func hours(_ hours: Int, _ minutes: Int) -> String {
            String(localized: "\(hours)h \(minutes)m")
        }
    }
}
