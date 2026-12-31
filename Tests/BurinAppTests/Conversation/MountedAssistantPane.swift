//
//  MountedAssistantPane.swift
//  BurinAppTests
//
//  The real assistant pane in a window that is never shown.
//

import AppKit
import SwiftUI
import Vision
import AcceptanceSupport
import XCTest
@testable import BurinApp

enum AssistantPaneFixture {
    /// Forty paragraphs with lists, links, a table, and eight code blocks.
    /// `tag` goes into every block, so a reply shares no cached work with another.
    static func longReply(tag: String = "one") -> String {
        (0..<40).map { index -> String in
            switch index % 5 {
            case 1:
                return "- Read `\(tag)\(index).swift` first\n- Then check **every** caller\n- See [the guide](https://example.com/\(index))"
            case 3:
                return "```swift\nfunc \(tag)\(index)(_ text: String) throws -> [Token] {\n    // Split once, then classify.\n    guard !text.isEmpty else { return [] }\n    return text.split(separator: \" \").map { Token(value: String($0), line: \(index)) }\n}\n```"
            case 4 where index == 24:
                return "| File | \(tag) |\n| --- | --- |\n| parser.swift | guard empty input |\n| lexer.swift | none |"
            default:
                return "Paragraph \(tag) \(index) explains why the parser returns early when the input is empty, what the caller sees, "
                    + "and how the *existing* tests cover it. It also names `Token` and the two call sites that changed, so the "
                    + "reader can check the claim without opening every file in the project."
            }
        }.joined(separator: "\n\n")
    }

    static func chunks(of text: String, count: Int) -> [String] {
        let characters = Array(text)
        let size = max(1, Int((Double(characters.count) / Double(count)).rounded(.up)))
        return stride(from: 0, to: characters.count, by: size).map {
            String(characters[$0..<min($0 + size, characters.count)])
        }
    }

    static func history(_ count: Int) -> [ChatEntry] {
        let start = Date(timeIntervalSince1970: 1_000_000)
        return (0..<count).map { index in
            let isUser = index.isMultiple(of: 2)
            return ChatEntry(
                kind: isUser ? .userMessage : .assistantText,
                text: isUser
                    ? "Question \(index): why does the parser fail on empty input?"
                    : "Answer \(index).\n\nThe parser returns early. It keeps **one** token per word and drops blank lines.\n\n- first point\n- second point",
                origin: isUser ? .ideUser : .transcript,
                stream: .conversation,
                timestamp: start.addingTimeInterval(Double(index))
            )
        }
    }
}

@MainActor
final class MountedAssistantPane {
    let manager: ConversationManager
    private(set) var delegate: IDEAgentDelegate
    let window: NSWindow
    let host: NSHostingView<AnyView>
    private let suite = "AssistantPane-\(UUID().uuidString)"
    private(set) var replyID = UUID()
    private var jump: ((String) -> Void)?

    init(messageCount: Int, size: CGSize = CGSize(width: 420, height: 760), dark: Bool = false) throws {
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
        manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        delegate = IDEAgentDelegate(manager: manager)
        host = NSHostingView(rootView: AnyView(EmptyView()))
        host.frame = CGRect(origin: .zero, size: size)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.rootView = AnyView(
            ScrollViewReader { [weak self, manager] proxy in
                LLMPanelView(conversation: manager, harnSidebarStore: HarnOrchestratorSidebarStore())
                    .onAppear { self?.jump = { proxy.scrollTo($0) } }
            }
                .frame(width: size.width, height: size.height)
                // The editor window puts the pane on this surface.
                .background(ThemeManager.shared.builtInColors(for: dark ? .dark : .light).panelBackground)
        )
        // A running turn keeps the pane from loading a chat saved by another test.
        manager.isProcessing = true
        window.contentView = host
        settle()
        manager.isProcessing = false
        manager.entries = AssistantPaneFixture.history(messageCount)
        settle()
    }

    func close() {
        window.contentView = nil
        window.close()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    // MARK: Streaming

    func beginReply(text: String = "", isStreaming: Bool = true) {
        var entry = ChatEntry(kind: .assistantText, text: text, isStreaming: isStreaming)
        entry.stream = .conversation
        replyID = entry.id
        delegate = IDEAgentDelegate(manager: manager)
        manager.tree.append(entry: entry, parentId: nil)
        manager.isProcessing = true
    }

    /// Sends one delta through the delegate and publishes it at once.
    func stream(_ delta: String) {
        delegate.agentDidReceiveTextDelta(delta, nodeId: replyID)
        delegate.flushPendingStreamingUpdatesForTests()
    }

    func finishReply() {
        manager.tree.updateEntry(id: replyID) { $0.isStreaming = false }
        manager.isProcessing = false
    }

    var replyText: String? { manager.tree.nodes[replyID]?.entry.text }

    func type(_ text: String) {
        NotificationCenter.default.post(
            name: .focusAIChatInput,
            object: manager,
            userInfo: [AssistiveCommandUserInfoKey.insertText: text, AssistiveCommandUserInfoKey.appendText: true]
        )
    }

    /// The draft as the text field itself holds it.
    func composerShows(_ draft: String) -> Bool {
        views(NSTextField.self).contains { $0.stringValue == draft }
            || views(NSTextView.self).contains { $0.string == draft }
    }

    // MARK: Scrolling

    func scrollView() throws -> NSScrollView {
        try XCTUnwrap(views(TranscriptScrollProbe.ProbeView.self).first?.enclosingScrollView)
    }

    func follower() throws -> TranscriptScrollFollower {
        try XCTUnwrap(views(TranscriptScrollProbe.ProbeView.self).first).follower
    }

    func offset() throws -> CGFloat { try scrollView().contentView.bounds.minY }

    func distanceFromEnd() throws -> CGFloat {
        let scrollView = try scrollView()
        let content = try XCTUnwrap(scrollView.documentView)
        return content.frame.height + scrollView.contentInsets.bottom - scrollView.contentView.bounds.maxY
    }

    /// Moves the way a trackpad does: AppKit brackets the move with live-scroll
    /// notifications and changes the clip view's offset.
    func scrollUp(by distance: CGFloat) throws {
        let scrollView = try scrollView()
        let content = try XCTUnwrap(scrollView.documentView)
        let end = max(0, content.frame.height - scrollView.contentView.bounds.height)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        let target = min(max(0, scrollView.contentView.bounds.minY - distance), end)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: target))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        settle()
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
    }

    /// The jump the VoiceOver timeline makes.
    func jump(to entry: ChatEntry) throws {
        try XCTUnwrap(jump)("entry-\(entry.id.uuidString)")
        settle()
    }

    /// The words drawn in the visible part of the transcript.
    func visibleWords() throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        // At one pixel per point, as on a CI runner, small text is misread.
        try VNImageRequestHandler(data: Self.image(of: scrollView(), pixelsPerPoint: 2)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    // MARK: Images

    func transcriptImage() throws -> Data { try Self.image(of: scrollView()) }

    /// Uses the screen's own scale unless `pixelsPerPoint` is given.
    static func image(of view: NSView, pixelsPerPoint: CGFloat? = nil) throws -> Data {
        let size = view.bounds.size
        let bitmap = try XCTUnwrap(pixelsPerPoint.map { scale in
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(size.width * scale),
                pixelsHigh: Int(size.height * scale),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        } ?? view.bitmapImageRepForCachingDisplay(in: view.bounds))
        bitmap.size = size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func views<View: NSView>(_ type: View.Type) -> [View] {
        var found: [View] = []
        var pending: [NSView] = [host]
        while let view = pending.popLast() {
            if let match = view as? View { found.append(match) }
            pending.append(contentsOf: view.subviews)
        }
        return found
    }

    // MARK: Run loop

    /// Runs queued SwiftUI updates, layout, and drawing to completion.
    func settle(passes: Int = 6) {
        for _ in 0..<passes { step() }
    }

    /// Rows fade in; wait that out before comparing pixels.
    func waitForAnimations() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        settle()
    }

    private func step() {
        RunLoop.main.run(mode: .default, before: Date())
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    /// Main-thread CPU time for `action` and every update it causes. CPU time
    /// rather than wall time, so other work on the machine does not count.
    func mainThreadMilliseconds(_ action: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        action()
        for _ in 0..<3 { step() }
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
    }
}
