//
//  MountedAssistantPane.swift
//  BurinAppTests
//
//  The real assistant pane in a window that is never shown.
//

import AppKit
import SwiftUI
import AcceptanceSupport
import Vision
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
    private let sidebar = HarnOrchestratorSidebarStore()
    private let dark: Bool
    private var proxy: ScrollViewProxy?

    init(messageCount: Int, project: String = "", size: CGSize = CGSize(width: 420, height: 760), dark: Bool = false) throws {
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
        manager = ConversationManager(defaults: defaults, workspaceSideEffectsEnabled: false)
        // Shows that project's chat list, without the folder being open here.
        manager.openProject(project)
        delegate = IDEAgentDelegate(manager: manager)
        host = NSHostingView(rootView: AnyView(EmptyView()))
        host.frame = CGRect(origin: .zero, size: size)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        self.dark = dark
        show(size)
        // A running turn keeps the pane from loading a chat saved by another test.
        manager.isProcessing = true
        window.contentView = host
        settle()
        manager.isProcessing = false
        manager.entries = AssistantPaneFixture.history(messageCount)
        settle()
    }

    func show(_ size: CGSize) {
        window.setContentSize(size)
        host.rootView = AnyView(
            ScrollViewReader { [weak self, manager, sidebar] proxy in
                LLMPanelView(conversation: manager, harnSidebarStore: sidebar)
                    .onAppear { self?.proxy = proxy }
            }
                .frame(width: size.width, height: size.height)
                .background(ThemeManager.shared.builtInColors(for: dark ? .dark : .light).panelBackground)
        )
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

    func type(_ text: String, append: Bool = true) {
        NotificationCenter.default.post(
            name: .focusAIChatInput,
            object: manager,
            userInfo: [AssistiveCommandUserInfoKey.insertText: text, AssistiveCommandUserInfoKey.appendText: append]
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
        try follower().jump(to: "entry-\(entry.id.uuidString)", using: XCTUnwrap(proxy))
        settle()
    }

    /// What the rows in the visible part of the transcript say, from what an
    /// assistive client is told, so the screen's scale does not matter.
    func visibleWords() throws -> String {
        let scrollView = try scrollView()
        let screen = window.convertToScreen(scrollView.convert(scrollView.bounds, to: nil))
        return AccessibilityProbe.texts(in: scrollView, inside: screen).joined(separator: "\n")
    }

    static func words(in view: NSView) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(data: image(of: view)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    // MARK: Images

    func transcriptImage() throws -> Data { try Self.image(of: scrollView()) }

    /// The lowest part of the list. A bar above the list can appear late and make the whole picture smaller.
    func imageOfTheEnd() throws -> Data {
        let whole = try XCTUnwrap(NSBitmapImageRep(data: transcriptImage())?.cgImage)
        let end = try XCTUnwrap(whole.cropping(to: CGRect(
            x: 0, y: whole.height * 3 / 5, width: whole.width, height: whole.height
        )))
        return try XCTUnwrap(NSBitmapImageRep(cgImage: end).representation(using: .png, properties: [:]))
    }

    static func image(of view: NSView) throws -> Data {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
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

    /// The steps that count, what they redrew, and what disturbed the others.
    struct StepRun: CustomStringConvertible {
        var counted = 0
        var disturbed = 0
        /// How often each service reported something, by name.
        var reports: [String: Int] = [:]
        var redraws: [ConversationRenderDiagnostics.Site: Int] = [:]

        var all: Int { counted + disturbed }
        func count(_ site: ConversationRenderDiagnostics.Site) -> Int { redraws[site, default: 0] }

        var description: String {
            let services = reports.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            return "\(counted) steps counted, \(disturbed) disturbed by reports from: \(services.isEmpty ? "nothing" : services)"
        }
    }

    /// Takes steps until `count` of them ran undisturbed.
    ///
    /// A pane that just appeared asks for the model list, local servers, saved keys, and the session's readiness.
    /// Each report redraws it, on a slow Mac seconds later. Only such a report disturbs a step, never a redraw: the
    /// step it arrives in and the one after it don't count, and two others replace them. Any later redraw counts.
    /// Steps that cause reports themselves use up the replacements, and that fails too.
    func steps(_ count: Int, _ step: (Int) -> Void) throws -> StepRun {
        var run = StepRun()
        let observations = [
            ModelRegistry.shared.objectWillChange.sink { run.reports["model list", default: 0] += 1 },
            BurinSessionReadiness.shared.objectWillChange.sink { run.reports["readiness", default: 0] += 1 },
            SecretsManager.shared.objectWillChange.sink { run.reports["saved keys", default: 0] += 1 },
            // Where a local server's answer is kept.
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .sink { _ in run.reports["settings", default: 0] += 1 }
        ]
        defer { observations.forEach { $0.cancel() } }
        var previousWasQuiet = false
        while run.counted < count {
            guard run.disturbed < count else {
                throw XCTestError(.failureWhileWaiting, userInfo: [NSLocalizedDescriptionKey: "Too few quiet steps: \(run)"])
            }
            let before = run.reports
            ConversationRenderDiagnostics.reset()
            step(run.all)
            settle(passes: 2)
            let isQuiet = run.reports == before
            if isQuiet && previousWasQuiet {
                run.counted += 1
                for site in ConversationRenderDiagnostics.Site.allCases {
                    run.redraws[site, default: 0] += ConversationRenderDiagnostics.count(site)
                }
            } else {
                run.disturbed += 1
            }
            previousWasQuiet = isQuiet
        }
        return run
    }

    /// Rows fade in; wait that out before comparing pixels.
    func waitForAnimations() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        settle()
    }

    /// A far jump lands on guessed row heights. SwiftUI then measures the rows it
    /// reached and may move the list again, on a busy Mac most of a second later.
    func waitUntilListRests() throws {
        let list = try scrollView()
        let content = try XCTUnwrap(list.documentView)
        waitForAnimations()
        TestWait.steady("the chat list at rest", turns: 30, limit: 10) {
            settle(passes: 1)
            return [list.contentView.bounds.minY, content.frame.height]
        }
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
