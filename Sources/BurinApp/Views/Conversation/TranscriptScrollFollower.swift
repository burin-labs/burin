//
//  TranscriptScrollFollower.swift
//  burin
//
//  Keeps the newest text in view while the reader is at the end of the
//  conversation, and leaves the reader alone everywhere else.
//

import AppKit
import SwiftUI

/// Watches the transcript's scroll view. Following stops when the reader moves
/// up and starts again when they return to the end, press the jump button, or
/// send a message. Content that grows or shrinks never changes that choice.
@MainActor
final class TranscriptScrollFollower: ObservableObject {
    @Published private(set) var isFollowing = true

    /// How close to the end still counts as being at the end.
    static let tolerance: CGFloat = 24

    private weak var scrollView: NSScrollView?
    private var observers: [NSObjectProtocol] = []
    private var isReaderScrolling = false
    private var isPinning = false
    private var lastOffset: CGFloat = 0
    /// True from a resize until the end of its run-loop turn. SwiftUI also
    /// moves the offset in that turn, once it has measured the new rows.
    private var isResizing = false
    /// Ends where the newest row does. SwiftUI guesses the height of rows it has
    /// not drawn, so the document can go on below every row, where nothing shows.
    weak var newestRow: NSView?
    /// How far the document goes on below the newest row.
    private var excess: CGFloat = 0
    private static let old = ProcessInfo.processInfo.environment["BURIN_OLD_END"] != nil
    /// Goes to the message of the last jump again, until the reader moves.
    private var jump: (() -> Void)?
    private var jumpedAt: TimeInterval = 0

    func attach(to scrollView: NSScrollView) {
        guard self.scrollView !== scrollView else { return }
        detach()
        self.scrollView = scrollView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        scrollView.documentView?.postsFrameChangedNotifications = true
        observe(NSScrollView.willStartLiveScrollNotification, scrollView) { $0.isReaderScrolling = true }
        observe(NSScrollView.didEndLiveScrollNotification, scrollView) {
            $0.isReaderScrolling = false
            $0.pinIfFollowing()
        }
        observe(NSView.boundsDidChangeNotification, scrollView.contentView) { $0.offsetChanged() }
        observe(NSView.frameDidChangeNotification, scrollView.contentView) {
            $0.resized()
            if !$0.isFollowing, !Self.old, let jump = $0.jump {
                FileHandle.standardError.write(Data("HELD the jump\n".utf8))
                jump()
            }
        }
        observe(NSView.frameDidChangeNotification, scrollView.documentView) { $0.resized() }
        pinIfFollowing()
    }

    func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        scrollView = nil
        isReaderScrolling = false
    }

    /// Goes to a message and holds it there when the list changes its height.
    func hold(_ jump: @escaping () -> Void) {
        self.jump = jump
        jumpedAt = ProcessInfo.processInfo.systemUptime
        jump()
    }

    /// Moves to the newest message and stays there.
    func follow() {
        jump = nil
        if !isFollowing { isFollowing = true }
        pinIfFollowing()
    }

    private func observe(
        _ name: Notification.Name,
        _ object: AnyObject?,
        _ handler: @escaping @MainActor (TranscriptScrollFollower) -> Void
    ) {
        guard let object else { return }
        // AppKit posts these on the main thread; no queue keeps the pin in the
        // same frame as the growth that caused it.
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self)
            }
        })
    }

    private struct Geometry {
        let offset: CGFloat
        /// The offset that shows the last line.
        let end: CGFloat
    }

    private func geometry(isLaidOut: Bool = false) -> Geometry? {
        guard let scrollView, let content = scrollView.documentView else { return nil }
        let clip = scrollView.contentView
        let insets = scrollView.contentInsets
        let rowEnd = Self.old ? nil : newestRow.flatMap { $0.window == nil ? nil : $0.convert($0.bounds, to: content).maxY }
        let below = max(content.frame.height - (rowEnd ?? .infinity), 0)
        // A growing reply makes the document higher before its row. Until both
        // are laid out, only a view without any row counts.
        excess = isLaidOut || below >= clip.bounds.height ? below : min(excess, below)
        let end = content.frame.height - excess + insets.bottom - clip.bounds.height
        return Geometry(offset: clip.bounds.minY, end: max(end, -insets.top))
    }

    private func resized() {
        pinIfFollowing()
        guard !isResizing else { return }
        isResizing = true
        DispatchQueue.main.async { [weak self] in
            self?.isResizing = false
            self?.pinIfFollowing(isLaidOut: true)
        }
    }

    /// A wheel without a gesture, a key or a click in the scroll bar. The app's
    /// last event can be older than the jump.
    private var isReaderActing: Bool {
        guard let event = NSApp.currentEvent, event.timestamp > jumpedAt else { return false }
        return [.scrollWheel, .keyDown, .leftMouseDown, .leftMouseDragged].contains(event.type)
    }

    private func offsetChanged() {
        guard !isPinning, let now = geometry() else { return }
        if jump != nil, isReaderScrolling || isReaderActing { jump = nil }
        let movedUp = now.offset < lastOffset - 0.5
        lastOffset = now.offset
        if now.end - now.offset <= Self.tolerance {
            if !isFollowing { isFollowing = true }
        } else if isReaderScrolling || !isResizing {
            if movedUp, isFollowing { isFollowing = false }
        } else {
            // SwiftUI moved it, not the reader. Put it back before this frame is
            // drawn: on a busy Mac the queued pin can come several frames later.
            pinIfFollowing()
        }
    }

    private func pinIfFollowing(isLaidOut: Bool = false) {
        guard isFollowing, !isReaderScrolling, !isPinning, let scrollView,
              let now = geometry(isLaidOut: isLaidOut) else { return }
        lastOffset = now.end
        guard abs(now.end - now.offset) > 0.5 else { return }
        isPinning = true
        scrollView.contentView.scroll(to: NSPoint(x: scrollView.contentView.bounds.minX, y: now.end))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isPinning = false
    }
}

/// Tells the follower where the newest row is.
struct NewestRowMarker: NSViewRepresentable {
    let follower: TranscriptScrollFollower

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        follower.newestRow = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// Finds the scroll view that encloses the transcript's rows.
struct TranscriptScrollProbe: NSViewRepresentable {
    let follower: TranscriptScrollFollower

    func makeNSView(context: Context) -> ProbeView { ProbeView(follower: follower) }
    func updateNSView(_ view: ProbeView, context: Context) {}
    static func dismantleNSView(_ view: ProbeView, coordinator: ()) { view.follower.detach() }

    final class ProbeView: NSView {
        let follower: TranscriptScrollFollower

        init(follower: TranscriptScrollFollower) {
            self.follower = follower
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, let scrollView = enclosingScrollView { follower.attach(to: scrollView) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Shown only while the reader is away from the end.
struct JumpToLatestButton: View {
    @ObservedObject var follower: TranscriptScrollFollower

    var body: some View {
        if !follower.isFollowing {
            Button(action: follower.follow) {
                Label("Jump to latest", systemImage: "arrow.down")
                    .font(.burin(BurinFontSize.label, weight: .medium))
            }
            .buttonStyle(.burinStandard)
            .controlSize(.small)
            .background(BurinColors.appBackground, in: RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous))
            .help("Scroll to the newest message and keep following")
            .padding(.bottom, BurinSpacing.sm)
        }
    }
}
