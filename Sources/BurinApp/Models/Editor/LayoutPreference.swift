//
//  LayoutPreference.swift
//  burin
//
//  Persisted editor shell layout and panel visibility preferences.
//

import SwiftUI
import os

private let layoutPreferenceLogger = Logger(subsystem: "com.burin.code", category: "LayoutPreference")

enum PanelPosition: String, CaseIterable, Codable {
    case left, right, bottom
}

extension Notification.Name {
    static let layoutPreferenceDidSave = Notification.Name("burin.layoutPreferenceDidSave")
}

struct LayoutPreference: Codable {
    var fileTreePosition: PanelPosition = .left
    var llmPanelPosition: PanelPosition = .right
    var terminalPosition: PanelPosition = .bottom
    var debugSidebarPosition: PanelPosition = .right
    var fileTreeWidth: CGFloat = 240
    var llmPanelWidth: CGFloat = 320
    var terminalHeight: CGFloat = 180
    /// Off until a command, a run, or the person opens it.
    var showTerminal: Bool = false
    var showLLMPanel: Bool = true
    var showFileSidebar: Bool = true
    var lastFileTreeWidth: CGFloat = 240
    var lastLLMPanelWidth: CGFloat = 320
    var lastTerminalHeight: CGFloat = 180
    /// Keeps the debug bar on screen between sessions. It always shows while debugging.
    var keepDebugBarVisible: Bool = false
    var showSessionPane: Bool = false
    var sessionPaneWidth: CGFloat = 360
    var bottomPanelSelectedTab: String = "terminal"

    static let defaultLayout = LayoutPreference()

    func hasSamePanePositions(as other: LayoutPreference) -> Bool {
        fileTreePosition == other.fileTreePosition
            && llmPanelPosition == other.llmPanelPosition
            && terminalPosition == other.terminalPosition
            && debugSidebarPosition == other.debugSidebarPosition
    }

    private static let storageKey = "burin_layoutPreference"

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fileTreePosition = try container.decodeIfPresent(PanelPosition.self, forKey: .fileTreePosition) ?? fileTreePosition
        llmPanelPosition = try container.decodeIfPresent(PanelPosition.self, forKey: .llmPanelPosition) ?? llmPanelPosition
        terminalPosition = try container.decodeIfPresent(PanelPosition.self, forKey: .terminalPosition) ?? terminalPosition
        debugSidebarPosition = try container.decodeIfPresent(PanelPosition.self, forKey: .debugSidebarPosition)
            ?? debugSidebarPosition
        fileTreeWidth = try container.decodeIfPresent(CGFloat.self, forKey: .fileTreeWidth) ?? fileTreeWidth
        llmPanelWidth = try container.decodeIfPresent(CGFloat.self, forKey: .llmPanelWidth) ?? llmPanelWidth
        terminalHeight = try container.decodeIfPresent(CGFloat.self, forKey: .terminalHeight) ?? terminalHeight
        showTerminal = try container.decodeIfPresent(Bool.self, forKey: .showTerminal) ?? showTerminal
        showLLMPanel = try container.decodeIfPresent(Bool.self, forKey: .showLLMPanel) ?? showLLMPanel
        showFileSidebar = try container.decodeIfPresent(Bool.self, forKey: .showFileSidebar) ?? showFileSidebar
        lastFileTreeWidth = try container.decodeIfPresent(CGFloat.self, forKey: .lastFileTreeWidth) ?? lastFileTreeWidth
        lastLLMPanelWidth = try container.decodeIfPresent(CGFloat.self, forKey: .lastLLMPanelWidth) ?? lastLLMPanelWidth
        lastTerminalHeight = try container.decodeIfPresent(CGFloat.self, forKey: .lastTerminalHeight) ?? lastTerminalHeight
        keepDebugBarVisible = try container.decodeIfPresent(Bool.self, forKey: .keepDebugBarVisible) ?? keepDebugBarVisible
        showSessionPane = try container.decodeIfPresent(Bool.self, forKey: .showSessionPane) ?? showSessionPane
        sessionPaneWidth = try container.decodeIfPresent(CGFloat.self, forKey: .sessionPaneWidth) ?? sessionPaneWidth
        bottomPanelSelectedTab = try container.decodeIfPresent(String.self, forKey: .bottomPanelSelectedTab)
            ?? bottomPanelSelectedTab
    }

    static func load(defaults: UserDefaults = .standard) -> LayoutPreference {
        guard let data = defaults.data(forKey: storageKey) else {
            return .defaultLayout
        }
        do {
            return try JSONDecoder().decode(LayoutPreference.self, from: data)
        } catch {
            layoutPreferenceLogger.error("Failed to decode layout preference: \(error.localizedDescription)")
            return .defaultLayout
        }
    }

    func save(defaults: UserDefaults = .standard) {
        do {
            let data = try JSONEncoder().encode(self)
            defaults.set(data, forKey: Self.storageKey)
            NotificationCenter.default.post(name: .layoutPreferenceDidSave, object: nil)
        } catch {
            layoutPreferenceLogger.error("Failed to encode layout preference: \(error.localizedDescription)")
        }
    }
}
