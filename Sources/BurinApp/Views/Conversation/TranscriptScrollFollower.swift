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
    /// Scrolls to a row, also one that is not laid out.
    var scrollToRow: ((String) -> Void)?
    /// The message jumped to, until the reader does anything or the chat goes on.
    private var jump: String? {
        didSet {
            if let old = jumpEnd, jump == nil {
                NSEvent.removeMonitor(old)
                jumpEnd = nil
            } else if jump != nil, jumpEnd == nil {
                let input: NSEvent.EventTypeMask = [.keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown]
                jumpEnd = NSEvent.addLocalMonitorForEvents(matching: input) { [weak self] event in
                    MainActor.assumeIsolated { self?.endJump() }
                    return event
                }
            }
        }
    }
    private var jumpEnd: Any?
    /// How long the list has stayed still there; it is asked again until `arrived`.
    private var stillTurns = 0
    private static let arrived = 5

    func attach(to scrollView: NSScrollView) {
        guard self.scrollView !== scrollView else { return }
        detach()
        self.scrollView = scrollView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        scrollView.documentView?.postsFrameChangedNotifications = true
        observe(NSScrollView.willStartLiveScrollNotification, scrollView) {
            $0.isReaderScrolling = true
            $0.jump = nil
        }
        observe(NSScrollView.didEndLiveScrollNotification, scrollView) {
            $0.isReaderScrolling = false
            $0.pinIfFollowing()
        }
        observe(NSView.boundsDidChangeNotification, scrollView.contentView) { $0.offsetChanged() }
        observe(NSView.frameDidChangeNotification, scrollView.contentView) { $0.resized() }
        observe(NSView.frameDidChangeNotification, scrollView.documentView) { $0.resized() }
        pinIfFollowing()
    }

    func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        scrollView = nil
        isReaderScrolling = false
        jump = nil
    }

    /// Moves to the newest message and stays there.
    func follow() {
        jump = nil
        if !isFollowing { isFollowing = true }
        pinIfFollowing()
    }

    /// SwiftUI scrolls to a far row by guessing the heights between, then measures
    /// the rows it reached, which moves the list again, sometimes much later. So ask
    /// until it stays still, and again whenever the list moves itself.
    func jump(to row: String) {
        if isFollowing { isFollowing = false }
        jump = row
        stillTurns = 0
        keepJumping()
    }

    func endJump() { jump = nil }

    private func keepJumping() {
        guard let row = jump else { return }
        let before = geometry
        scrollToRow?(row)
        scrollView?.window?.contentView?.layoutSubtreeIfNeeded()
        stillTurns = geometry == before ? stillTurns + 1 : 0
        if stillTurns == Self.arrived {
            if let now = geometry, now.end - now.offset <= Self.tolerance { follow() }
        } else {
            DispatchQueue.main.async { [weak self] in self?.keepJumping() }
        }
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

    private struct Geometry: Equatable {
        let offset: CGFloat
        /// The offset that shows the last line.
        let end: CGFloat
    }

    private var geometry: Geometry? {
        guard let scrollView, let content = scrollView.documentView else { return nil }
        let clip = scrollView.contentView
        let insets = scrollView.contentInsets
        let end = content.frame.height + insets.bottom - clip.bounds.height
        return Geometry(offset: clip.bounds.minY, end: max(end, -insets.top))
    }

    private func resized() {
        pinIfFollowing()
        guard !isResizing else { return }
        isResizing = true
        DispatchQueue.main.async { [weak self] in
            self?.isResizing = false
            self?.pinIfFollowing()
        }
    }

    private func offsetChanged() {
        guard !isPinning, let now = geometry else { return }
        let movedUp = now.offset < lastOffset - 0.5
        lastOffset = now.offset
        if jump != nil {
            guard stillTurns == Self.arrived else { return }
            if isResizing {
                stillTurns = 0
                DispatchQueue.main.async { [weak self] in self?.keepJumping() }
                return
            }
            jump = nil
        }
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

    private func pinIfFollowing() {
        guard isFollowing, !isReaderScrolling, !isPinning, let scrollView, let now = geometry else { return }
        lastOffset = now.end
        guard abs(now.end - now.offset) > 0.5 else { return }
        isPinning = true
        scrollView.contentView.scroll(to: NSPoint(x: scrollView.contentView.bounds.minX, y: now.end))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isPinning = false
    }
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
