import AppKit
import SwiftUI
import XCTest
import AcceptanceSupport
@testable import BurinApp

@MainActor
final class CanonicalHydrationPane {
    let manager: ConversationManager
    private let suite = "CanonicalPaneHydration-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let window: NSWindow

    init(projectRoot: String) throws {
        defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
        manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        manager.openProject(projectRoot)
        manager.projectRoot = projectRoot
        let pane = LLMPanelView(conversation: manager, harnSidebarStore: HarnOrchestratorSidebarStore(),
                                showsSideChatWorkspace: false)
        let host = NSHostingView(rootView: pane)
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 640)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }

    func close() {
        window.contentView = nil
        window.orderOut(nil)
        TestUserDefaults.deleteSuite(named: suite)
    }
}
