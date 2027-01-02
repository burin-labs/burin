//
//  Strings+Pairing.swift
//  BurinCompanion
//

import Foundation

extension L10n {
    enum Pairing {
        static let title = String(localized: "Pair with Burin Code")
        static let hostsHeader = String(localized: "Macs running Burin Code")
        static let subtitle = String(localized: "Sketch here and send it to the agent on your Mac.")
        static let steps = [
            String(localized: "Open Burin Code on your Mac."),
            String(localized: "Choose AI ▸ Pair iPad."),
            String(localized: "Keep both on the same Wi-Fi network.")
        ]
        static let searching = String(localized: "Looking for your Mac…")
        static let searchAgain = String(localized: "Search again")
        static let saveFailed = String(localized: "This iPad couldn't save the pairing. Pair again from your Mac.")

        static func confirmOn(_ host: String) -> String {
            String(localized: "Confirm on \(host)")
        }
        static func confirmFooter(_ host: String) -> String {
            String(localized: "If \(host) shows the same code, click Pair there. If it doesn't, don't pair: someone else may be on this network.")
        }
        static func codeAccessibility(_ spokenCode: String) -> String {
            String(localized: "Pairing code \(spokenCode)")
        }
        static func unreachable(_ host: String) -> String {
            String(localized: "\(host) isn't answering. Make sure Burin Code is open on that Mac and on the same network. This iPad keeps trying.")
        }
        static func connectFailed(_ host: String) -> String {
            String(localized: "Couldn't finish connecting to \(host). Make sure Burin Code is open on that Mac and on the same network.")
        }
    }
}
