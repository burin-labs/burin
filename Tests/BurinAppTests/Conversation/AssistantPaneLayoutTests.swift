//
//  AssistantPaneLayoutTests.swift
//  BurinAppTests
//
//  One header row, and model and mode in the composer. Set BURIN_RENDER_DIR to
//  also write each state as an image.
//

import AppKit
import BurinCore
import SwiftUI
import AcceptanceSupport
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class AssistantPaneLayoutTests: XCTestCase {
    private var projectRoot: URL!
    private var project: ProjectServices!

    override func setUp() async throws {
        try await super.setUp()
        projectRoot = FileManager.default.temporaryDirectory.appendingPathComponent("AssistantPane-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        project = .at(projectRoot.path)
        await project.chatHistory.load()
    }

    override func tearDown() async throws {
        project = nil
        try? FileManager.default.removeItem(at: projectRoot)
        ThemeManager.shared.colorScheme = .defaultScheme
        try await super.tearDown()
    }

    func testControlsStayReachableAndTabsNeedTwoChats() throws {
        try assertReachable(tabs: 0)
        for dark in [false, true] {
            useScheme(dark: dark)
            for width in [CGFloat(300), 420] {
                let pane = try MountedAssistantPane(messageCount: 0, project: projectRoot.path, size: CGSize(width: width, height: 760), dark: dark)
                defer { pane.close() }
                pane.waitForAnimations()
                try render(pane, "empty-\(Int(width))", dark: dark)
            }
        }

        project.chatHistory.createConversation(title: "Fix the parser")
        try assertReachable(tabs: 0)
        project.chatHistory.createConversation(title: "Website launch")
        try assertReachable(tabs: 2)
        for dark in [false, true] {
            useScheme(dark: dark)
            let pane = try MountedAssistantPane(messageCount: 6, project: projectRoot.path, dark: dark)
            defer { pane.close() }
            pane.waitForAnimations()
            try render(pane, "chat", dark: dark)
            pane.beginReply()
            pane.stream("I read the parser first.\n\n```swift\nguard !input.isEmpty else { return [] }\n```\n\nNext, a test.")
            try pane.scrollUp(by: 120)
            pane.waitForAnimations()
            try render(pane, "scrolled-up", dark: dark)
        }
    }

    func testStatusBannerShowsAndCopiesTheWholeCommand() throws {
        let banner = try XCTUnwrap(LLMPanelView.ollamaBanner(
            available: true, membership: .noSupportedInstalled(recommended: "gemma4:26b-a4b-it-q4_K_M"), modelID: "gemma4:26b"
        ))
        XCTAssertEqual(
            AssistantStatusBanner.command(in: try AttributedString(markdown: banner.message)),
            "ollama pull gemma4:26b-a4b-it-q4_K_M"
        )
        let narrow = NSHostingView(rootView: AssistantStatusBanner(banner: banner).frame(width: 300))
        let wide = NSHostingView(rootView: AssistantStatusBanner(banner: banner).frame(width: 900))
        XCTAssertGreaterThan(narrow.fittingSize.height, wide.fittingSize.height + 20, "the message wraps, never truncates")
        for dark in [false, true] {
            useScheme(dark: dark)
            narrow.frame = CGRect(origin: .zero, size: narrow.fittingSize)
            narrow.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            narrow.layoutSubtreeIfNeeded()
            try write(MountedAssistantPane.image(of: narrow), "status-banner", dark: dark)
        }
    }

    func testStatusBannerTextIsReadable() throws {
        for dark in [false, true] {
            let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
            let pane = NSColor(ThemeManager.shared.builtInColors(for: dark ? .dark : .light).panelBackground)
            var ratio = 0.0
            appearance.performAsCurrentDrawingAppearance {
                let ground = Self.blend(NSColor.orange.withAlphaComponent(0.08), over: pane)
                ratio = Self.contrast(Self.blend(.labelColor, over: ground), ground)
            }
            XCTAssertGreaterThanOrEqual(ratio, 4.5, dark ? "dark" : "light")
        }
    }

    /// The menu as AppKit shows it, in its emptiest state and with a chat to act on.
    func testMoreMenuHasNoStraySeparators() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu needs macOS 14.4") }
        project.chatHistory.createConversation(title: "Fix the parser")
        for side in [false, true] {
            for tabs in [false, true] {
                for mode in [ChatMode.agent, .ask] {
                    for folder in ["", projectRoot.path] {
                        for messages in [0, 2] {
                            let suite = "MoreMenu-\(UUID().uuidString)"
                            let defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
                            defer { defaults.removePersistentDomain(forName: suite) }
                            let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
                            manager.openProject(projectRoot.path)
                            manager.projectRoot = folder
                            manager.chatMode = mode
                            manager.entries = AssistantPaneFixture.history(messages)
                            let panel = LLMPanelView(
                                conversation: manager,
                                harnSidebarStore: HarnOrchestratorSidebarStore(),
                                showsSideChatWorkspace: side,
                                showsConversationTabs: tabs
                            )
                            let menu = NSHostingMenu(rootView: panel.moreMenuItems)
                            menu.update()
                            let items = menu.items.filter { !$0.isHidden }
                            let separators = items.map(\.isSeparatorItem)
                            let state = "side=\(side) tabs=\(tabs) \(mode) project=\(!folder.isEmpty) messages=\(messages): "
                                + items.map { $0.isSeparatorItem ? "|" : $0.title }.joined(separator: ", ")
                            XCTAssertEqual(items.first?.title, L10n.TranscriptDensity.title, state)
                            XCTAssertNotEqual(separators.last, true, state)
                            XCTAssertFalse(zip(separators, separators.dropFirst()).contains { $0 && $1 }, state)
                        }
                    }
                }
            }
        }
    }

    private static func blend(_ top: NSColor, over bottom: NSColor) -> [Double] {
        let above = top.usingColorSpace(.sRGB)!, below = bottom.usingColorSpace(.sRGB)!
        return blend(above, over: [below.redComponent, below.greenComponent, below.blueComponent])
    }

    private static func blend(_ top: NSColor, over bottom: [Double]) -> [Double] {
        let above = top.usingColorSpace(.sRGB)!
        return zip([above.redComponent, above.greenComponent, above.blueComponent], bottom).map {
            $0 * above.alphaComponent + $1 * (1 - above.alphaComponent)
        }
    }

    /// WCAG contrast ratio.
    private static func contrast(_ first: [Double], _ second: [Double]) -> Double {
        func luminance(_ color: [Double]) -> Double {
            zip(color, [0.2126, 0.7152, 0.0722]).reduce(0) { total, part in
                total + part.1 * (part.0 <= 0.04045 ? part.0 / 12.92 : pow((part.0 + 0.055) / 1.055, 2.4))
            }
        }
        let pair = [luminance(first), luminance(second)].sorted()
        return (pair[1] + 0.05) / (pair[0] + 0.05)
    }

    /// Every control the old rows held is still in the pane, by the name
    /// VoiceOver reads or the identifier automation uses.
    private func assertReachable(tabs: Int) throws {
        let suite = "AssistantPaneLayout-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        manager.openProject(projectRoot.path)
        let panel = LLMPanelView(
            conversation: manager,
            harnSidebarStore: HarnOrchestratorSidebarStore()
        )
        let body = try panel.panelBody.inspect()
        for identifier in [
            "chat-mode-picker", "chat-model-picker", "chat-composer-input", "chat-composer-attach",
            "assistant-turn-access", "session-inputs-open"
        ] {
            XCTAssertNoThrow(try body.find(viewWithAccessibilityIdentifier: identifier), identifier)
        }
        for label in ["New chat", "More chat actions"] {
            XCTAssertNoThrow(try body.find(viewWithAccessibilityLabel: label), label)
        }
        XCTAssertNoThrow(try body.find(TranscriptDensityMenuItems.self), "transcript density")
        for mode in ChatMode.visibleCases {
            XCTAssertNoThrow(try body.find(text: mode.displayName), mode.displayName)
        }
        // The strip offers a fitted and a scrolling layout, each with every tab.
        XCTAssertEqual(body.findAll(ChatTabView.self).count, tabs * 2)
    }

    private func useScheme(dark: Bool) {
        ThemeManager.shared.colorScheme = dark ? .dark : .light
    }

    private func render(_ pane: MountedAssistantPane, _ name: String, dark: Bool) throws {
        try write(MountedAssistantPane.image(of: pane.host), name, dark: dark)
    }

    private func write(_ image: Data, _ name: String, dark: Bool) throws {
        guard let directory = ProcessInfo.processInfo.environment["BURIN_RENDER_DIR"] else { return }
        try image.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
    }
}
