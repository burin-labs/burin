//
//  ACPBridge.swift
//  burin
//
//  Status-bar projection of project configuration. Harn owns agent execution
//  and transport; `EditorStatusBar` reads this bridge for its status pill.
//

import BurinCore
import Foundation
import SwiftUI

@MainActor
final class ACPBridge: ObservableObject {
    static let shared = ACPBridge()

    @Published var isRunning = false
    @Published var connectedAgents = 0

    private var projectRoot: String?

    func configure(projectRoot: String) {
        self.projectRoot = projectRoot
        isRunning = true
    }

    var statusText: String {
        if !isRunning { return String(localized: "Agents off") }
        if connectedAgents > 0 {
            return String(localized: "Connected agents: \(connectedAgents)")
        }
        return String(localized: "Agents ready")
    }
}
