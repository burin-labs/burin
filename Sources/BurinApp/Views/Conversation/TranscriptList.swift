//
//  TranscriptList.swift
//  burin
//
//  The transcript's rows and where the reader is in them. Each row is a SwiftUI
//  view in its own host. The list knows every row's height, measured or its own
//  guess, puts the rows itself, and is the only one that moves itself apart from
//  the reader.
//
//  Not a lazy stack: that guesses heights too, but corrects them in later frames,
//  so text jumps and a far jump misses. Not an NSTableView: that one builds half
//  of all its rows when a tall row at the end changes its height.
//

import AppKit
import SwiftUI

/// Whether the list keeps its end in view.
@MainActor
final class TranscriptFollower: ObservableObject {
    @Published fileprivate(set) var isFollowing = true
    fileprivate weak var list: TranscriptListView?

    /// Moves to the newest message and stays there.
    func follow() { list?.follow() }
}

struct TranscriptList: NSViewRepresentable {
    let rows: [TranscriptListView.Row]
    let bottomPadding: CGFloat
    let follower: TranscriptFollower

    func makeNSView(context: Context) -> TranscriptListView { TranscriptListView(follower: follower) }

    func updateNSView(_ list: TranscriptListView, context: Context) {
        list.show(rows, bottomPadding: bottomPadding, environment: context.environment)
    }
}

@MainActor
final class TranscriptListView: NSScrollView {
    struct Row {
        let id: String
        /// Its text is still arriving.
        let isStreaming: Bool
        /// What VoiceOver says for a row that is not drawn.
        let label: () -> String
        let content: () -> AnyView
    }

    /// What stays where it is when heights change.
    private enum Place: Equatable {
        case end
        /// A row and how far its top is below the top of the view.
        case row(String, distance: CGFloat)
    }

    private var place = Place.end {
        didSet { if follower.isFollowing != (place == .end) { follower.isFollowing.toggle() } }
    }
    let follower: TranscriptFollower
    private let list = RowsView()
    private var rows: [Row] = []
    private var indexes: [String: Int] = [:]
    /// As last measured. Out of view a row can have changed since.
    private var heights: [String: CGFloat] = [:]
    /// Where each row starts, and after the last one where the rows end.
    private var tops: [CGFloat] = [0]
    /// The rows in view, and those out of view that hold something the reader did.
    private var hosts: [String: RowHost] = [:]
    var hostCount: Int { hosts.count }
    private var stands: [String: RowStand] = [:]
    private var unmeasured: Set<String> = []
    /// New rows of the chat on screen, which fade in.
    private var arriving: Set<String> = []
    private var environment = EnvironmentValues()
    private var bottomPadding: CGFloat = 0
    private var width: CGFloat = 0
    private var isMoving = false
    private var isCatchingUp = false
    /// Where the reader's gesture last left the list, while it runs.
    private var gestureOffset: CGFloat?
    private var readsUpward = false
    private var focus: NSKeyValueObservation?

    private static let roughHeight: CGFloat = 100
    /// How close to the end still counts as being at the end.
    private static let endTolerance: CGFloat = 24
    /// What an arrow key moves, and what stays in view after a page.
    private static let lineStep: CGFloat = 40

    init(follower: TranscriptFollower) {
        self.follower = follower
        super.init(frame: .zero)
        follower.list = self
        documentView = list
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
        center.addObserver(self, selector: #selector(gestureBegan), name: NSScrollView.willStartLiveScrollNotification, object: self)
        center.addObserver(self, selector: #selector(gestureEnded), name: NSScrollView.didEndLiveScrollNotification, object: self)
        list.rowElements = { [weak self] in self?.rowElements() ?? [] }
        list.onPrepare = { [weak self] in self?.needsLayout = true }
        let rotor = NSAccessibilityCustomRotor(label: NSLocalizedString("Agent timeline", comment: ""), itemSearchDelegate: self)
        rotor.itemLoadingDelegate = self
        list.setAccessibilityCustomRotors([rotor])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Content

    func show(_ new: [Row], bottomPadding: CGFloat, environment: EnvironmentValues) {
        let old = indexes
        self.bottomPadding = bottomPadding
        self.environment = environment
        keepPlaceIfItsRowGoes(new: new)
        rows = []
        indexes = [:]
        for row in new where indexes[row.id] == nil {
            indexes[row.id] = rows.count
            rows.append(row)
        }
        // Another chat appears at once.
        let isSameChat = rows.first.map { old[$0.id] != nil } ?? false
        arriving = isSameChat ? arriving.union(indexes.keys.filter { old[$0] == nil }) : []
        heights = heights.filter { indexes[$0.key] != nil }
        stands = stands.filter { indexes[$0.key] != nil }
        for (id, host) in hosts {
            if indexes[id] == nil {
                host.removeFromSuperview()
                hosts[id] = nil
            } else if host.superview != nil {
                draw(host)
            }
        }
        stackRows()
        needsLayout = true
    }

    func follow() {
        place = .end
        catchUp()
    }

    func jump(to id: String) {
        guard indexes[id] != nil else { return }
        place = .row(id, distance: 0)
        catchUp()
        // Near the end of the chat the row cannot reach the top.
        rememberPlace()
    }

    /// The person uses a row, which may open it. Its top stays where it is.
    private func hold(_ id: String) {
        guard place != .end, let index = indexes[id] else { return }
        place = .row(id, distance: tops[index] - contentView.bounds.minY)
    }

    /// The row that was held can go. Then the next one left is held, and in a
    /// chat with none of the old rows the end.
    private func keepPlaceIfItsRowGoes(new: [Row]) {
        guard case .row(let id, _) = place, let index = indexes[id] else { return }
        let left = Set(new.map(\.id))
        guard !left.contains(id) else { return }
        if let next = rows.indices[index...].first(where: { left.contains(rows[$0].id) }) {
            place = .row(rows[next].id, distance: tops[next] - contentView.bounds.minY)
        } else {
            place = .end
        }
    }

    // MARK: Heights

    private func draw(_ host: RowHost) {
        guard let index = indexes[host.id] else { return }
        // The row is offered the same size when it is measured and when it is
        // placed, so SwiftUI works its layout out once. Without the least height
        // of 0 it centers a row that opens, which then slides up to its place.
        host.rootView = AnyView(
            rows[index].content()
                .frame(width: width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                .transformEnvironment(\.self) { [environment] own in
                    // Whether VoiceOver reads is for the host to say. Without that it gets no words.
                    let isRead = own.accessibilityEnabled
                    own = environment
                    own.accessibilityEnabled = isRead
                }
        )
        host.isDrawnAnew = true
        unmeasured.insert(host.id)
    }

    /// Hosts also ask for a layout when the list itself moves them.
    private func heightChanged(of host: RowHost) {
        guard !isMoving, host.superview != nil else { return }
        // What the person types is in the row, also once the focus has left it.
        if hasFocus(host) { host.isKept = true }
        unmeasured.insert(host.id)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        catchUp()
    }

    /// Measures the rows that are in view and new or changed, and puts the list
    /// back where it was, until no new row comes in. Each row is measured once a
    /// turn, so one that answers differently every time cannot keep it busy.
    private func catchUp() {
        guard !isCatchingUp, contentView.bounds.width > 0 else { return }
        isCatchingUp = true
        defer { isCatchingUp = false }
        moving {
            var rounds = 0
            repeat {
                rounds += 1
                if contentView.bounds.width != width {
                    let scale = width / contentView.bounds.width
                    if scale > 0 { heights = heights.mapValues { ($0 * scale).rounded() } }
                    width = contentView.bounds.width
                    for host in hosts.values where host.superview != nil { draw(host) }
                }
                measure()
                restorePlace()
                putRows()
                list.layoutSubtreeIfNeeded()
            } while !unmeasured.isEmpty && rounds < 20
        }
        arriving = []
    }

    private func measure() {
        let pending = unmeasured
        unmeasured = []
        for host in pending.compactMap({ hosts[$0] }) {
            let height = max(1, host.measuredHeight())
            let isOwnChange = !host.isDrawnAnew && heights[host.id] != height
            host.isDrawnAnew = false
            if isOwnChange, let index = indexes[host.id], !rows[index].isStreaming {
                // Nothing new arrived, so the person opened something in it, by
                // mouse, by key or through VoiceOver.
                host.isKept = true
            }
            heights[host.id] = height
            host.isInPlace = true
        }
        stackRows()
    }

    private func stackRows() {
        tops = [0]
        tops.reserveCapacity(rows.count + 1)
        for row in rows { tops.append((tops.last ?? 0) + (heights[row.id] ?? Self.roughHeight)) }
        let size = NSSize(width: max(1, width), height: max(1, (tops.last ?? 0) + bottomPadding))
        if list.frame.size != size { moving { list.setFrameSize(size) } }
    }

    /// The rows with any part between two offsets.
    private func rows(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        guard !rows.isEmpty, bottom > top else { return 0..<0 }
        func first(where isPast: (CGFloat) -> Bool) -> Int {
            var low = 0, high = rows.count
            while low < high {
                let middle = (low + high) / 2
                if isPast(tops[middle + 1]) { high = middle } else { low = middle + 1 }
            }
            return low
        }
        let start = first { $0 > top }
        let end = min(rows.count, first { $0 >= bottom } + 1)
        return min(start, end)..<end
    }

    /// Hosts for the rows in view and in what AppKit prepares next to it.
    private func putRows() {
        let visible = contentView.bounds
        let near = list.near.intersects(visible) ? list.near.union(visible) : visible
        let wanted = rows(from: near.minY, to: near.maxY)
        for (id, host) in hosts where host.superview != nil && !wanted.contains(indexes[id] ?? -1) {
            if hasFocus(host), let index = indexes[id] {
                // What the person types into stays, wherever the row now is.
                host.frame.origin.y = tops[index]
                continue
            }
            host.removeFromSuperview()
            host.isInPlace = false
            unmeasured.remove(id)
            if !host.isKept { hosts[id] = nil }
        }
        for index in wanted {
            let id = rows[index].id
            let host = hosts[id] ?? newHost(id)
            hosts[id] = host
            let frame = NSRect(x: 0, y: tops[index], width: width, height: tops[index + 1] - tops[index])
            if host.frame != frame { host.frame = frame }
            guard host.superview == nil else { continue }
            draw(host)
            list.addSubview(host)
            if arriving.contains(id) { fadeIn(host) }
        }
    }

    private func newHost(_ id: String) -> RowHost {
        let host = RowHost(id: id)
        host.onChange = { [weak self] in self?.heightChanged(of: $0) }
        host.onUse = { [weak self] host in
            host.isKept = true
            self?.hold(host.id)
        }
        return host
    }

    private func fadeIn(_ host: RowHost) {
        guard !AccessibilityPreferences.shouldReduceMotion() else { return }
        host.alphaValue = 0
        NSAnimationContext.runAnimationGroup {
            $0.duration = BurinMotion.Speed.standard.duration
            host.animator().alphaValue = 1
        }
    }

    // MARK: Keys

    /// These reach the list when its rows' view has the focus, or a row that has no use for them.
    override func keyDown(with event: NSEvent) {
        let view = contentView.bounds
        let target: CGFloat
        switch event.specialKey {
        case .upArrow: target = view.minY - Self.lineStep
        case .downArrow: target = view.minY + Self.lineStep
        case .pageUp: target = view.minY - view.height + Self.lineStep
        case .pageDown: target = view.minY + view.height - Self.lineStep
        case .home: target = 0
        case .end: return follow()
        default: return super.keyDown(with: event)
        }
        contentView.scroll(to: NSPoint(x: 0, y: min(max(0, target), end)))
        reflectScrolledClipView(contentView)
    }

    /// Tab also reaches a row just out of view, which then has to be seen. A
    /// click moves nothing: the text would slide away under the mouse.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focus = window?.observe(\.firstResponder) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, window.keyViewSelectionDirection != .directSelection,
                      let view = window.firstResponder as? NSView, view !== self.list, view.isDescendant(of: self.list) else { return }
                view.scrollToVisible(view.bounds)
            }
        }
    }

    private func hasFocus(_ host: RowHost) -> Bool {
        (window?.firstResponder as? NSView)?.isDescendant(of: host) ?? false
    }

    // MARK: Place

    private var end: CGFloat { max(0, list.frame.height - contentView.bounds.height) }

    private func moving(_ action: () -> Void) {
        let wasMoving = isMoving
        isMoving = true
        action()
        isMoving = wasMoving
    }

    private func restorePlace() {
        let target: CGFloat
        switch place {
        case .end: target = end
        case .row(let id, let distance):
            guard let index = indexes[id] else { return }
            target = min(max(0, tops[index] - distance), end)
        }
        guard abs(contentView.bounds.minY - target) > 0.25 else { return }
        contentView.scroll(to: NSPoint(x: 0, y: target))
        // Only the reader's own movement says which way the gesture goes.
        if gestureOffset != nil { gestureOffset = contentView.bounds.minY }
        reflectScrolledClipView(contentView)
    }

    @objc private func gestureBegan() {
        gestureOffset = contentView.bounds.minY
        readsUpward = false
    }

    /// Momentum has ended too. What was held stays held: a row that came in at
    /// the top can still load.
    @objc private func gestureEnded() {
        gestureOffset = nil
        readsUpward = false
    }

    @objc private func boundsChanged() {
        guard !isMoving else { return }
        if let last = gestureOffset, last != contentView.bounds.minY {
            readsUpward = contentView.bounds.minY < last
            gestureOffset = contentView.bounds.minY
        }
        rememberPlace()
        needsLayout = true
    }

    override func tile() { moving { super.tile() } }

    override func setFrameSize(_ size: NSSize) {
        moving { super.setFrameSize(size) }
        // SwiftUI sets this inside its own layout, after the list's turn.
        catchUp()
    }

    private func rememberPlace() {
        let offset = contentView.bounds.minY
        if end - offset <= Self.endTolerance {
            place = .end
            return
        }
        // A row that comes in from above may have another height than it had.
        // Hold on to the first one drawn, so the text being read stays still.
        let visible = rows(from: offset, to: contentView.bounds.maxY)
        let drawn = visible.filter { hosts[rows[$0].id]?.isInPlace == true }
        // During a gesture upward, rows come in at the top and can still grow
        // there, such as an image that loads. Hold what was on screen before them.
        let lowest = readsUpward ? drawn.last { tops[$0] >= offset } : nil
        guard let index = lowest ?? drawn.first ?? visible.first else { return }
        place = .row(rows[index].id, distance: tops[index] - offset)
    }
}

// MARK: - VoiceOver

extension TranscriptListView: @preconcurrency NSAccessibilityCustomRotorItemSearchDelegate, @preconcurrency NSAccessibilityElementLoading {
    /// Every row in order: the drawn ones themselves, and for each other one an
    /// element that comes into view when VoiceOver goes there.
    private func rowElements() -> [Any] {
        rows.indices.map { index in
            let row = rows[index]
            if let host = hosts[row.id], host.superview != nil { return host }
            let stand = stands[row.id] ?? RowStand(list: list) { [weak self] in self?.reveal(row.id) }
            stands[row.id] = stand
            stand.label = { row.label() }
            // AppKit would take a frame in the list's own space for one from the bottom.
            let frame = NSRect(x: 0, y: tops[index], width: width, height: tops[index + 1] - tops[index])
            stand.setAccessibilityFrame(window?.convertToScreen(list.convert(frame, to: nil)) ?? .zero)
            return stand
        }
    }

    private func reveal(_ id: String) {
        jump(to: id)
        guard let host = hosts[id] else { return }
        NSAccessibility.post(element: list, notification: .layoutChanged, userInfo: [.uiElements: [host]])
    }

    /// The rotor lists every row by its id. Its row is drawn once VoiceOver goes there.
    func rotor(
        _ rotor: NSAccessibilityCustomRotor,
        resultFor parameters: NSAccessibilityCustomRotor.SearchParameters
    ) -> NSAccessibilityCustomRotor.ItemResult? {
        let forward = parameters.searchDirection == .next
        let current = (parameters.currentItem?.itemLoadingToken as? String).flatMap { indexes[$0] }
        let left = forward ? Array(rows[((current ?? -1) + 1)...]) : rows[..<(current ?? rows.count)].reversed()
        let filter = parameters.filterString
        guard let next = left.first(where: { filter.isEmpty || $0.label().localizedCaseInsensitiveContains(filter) }) else { return nil }
        return NSAccessibilityCustomRotor.ItemResult(itemLoadingToken: next.id as NSString, customLabel: next.label())
    }

    func accessibilityElement(withToken token: NSAccessibilityLoadingToken) -> NSAccessibilityElementProtocol? {
        guard let id = token as? String else { return nil }
        jump(to: id)
        return hosts[id]
    }
}

/// Holds the rows. AppKit asks it to prepare what scrolling shows next; one
/// view's height to each side is enough.
private final class RowsView: NSView {
    var onPrepare: () -> Void = {}
    private(set) var near = NSRect.zero
    var rowElements: () -> [Any] = { [] }

    override var isFlipped: Bool { true }
    /// A scroll view gives the focus on to what it scrolls.
    override var acceptsFirstResponder: Bool { true }

    override func prepareContent(in rect: NSRect) {
        near = rect.intersection(visibleRect.insetBy(dx: 0, dy: -visibleRect.height))
        super.prepareContent(in: near)
        onPrepare()
    }

    override func accessibilityChildren() -> [Any]? { rowElements() }
}

/// Stands in for a row that is not drawn.
private final class RowStand: NSAccessibilityElement {
    private let reveal: @MainActor () -> Void
    /// Made from the row's whole text, so only when VoiceOver reads it.
    var label: @MainActor () -> String = { "" }

    @MainActor
    init(list: NSView, reveal: @escaping @MainActor () -> Void) {
        self.reveal = reveal
        super.init()
        setAccessibilityRole(.group)
        setAccessibilityParent(list)
    }

    override func accessibilityLabel() -> String? {
        let label = label
        return MainActor.assumeIsolated { label() }
    }

    override func setAccessibilityFocused(_ isFocused: Bool) {
        super.setAccessibilityFocused(isFocused)
        if isFocused { comeIntoView() }
    }

    override func accessibilityActionNames() -> [NSAccessibility.Action] { [NSAccessibility.Action(rawValue: "AXScrollToVisible")] }

    override func accessibilityPerformAction(_ action: NSAccessibility.Action) { comeIntoView() }

    private func comeIntoView() {
        let reveal = reveal
        MainActor.assumeIsolated { reveal() }
    }
}

/// One row's SwiftUI view. SwiftUI says through the intrinsic size when the
/// row's own content, and so its height, may have changed.
@MainActor
private final class RowHost: NSHostingView<AnyView> {
    let id: String
    /// The list gave it new content or another width since it was last measured.
    var isDrawnAnew = false
    /// Measured since it came into view, so the reader has seen it where it is.
    var isInPlace = false
    /// Stays when it leaves the view.
    var isKept = false
    var onUse: (RowHost) -> Void = { _ in }
    var onChange: (RowHost) -> Void = { _ in }
    private var isMeasuring = false

    init(id: String) {
        self.id = id
        super.init(rootView: AnyView(EmptyView()))
        sizingOptions = .intrinsicContentSize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @available(*, unavailable)
    required init(rootView: AnyView) { fatalError("init(rootView:) is not supported") }

    func measuredHeight() -> CGFloat {
        isMeasuring = true
        defer { isMeasuring = false }
        return intrinsicContentSize.height.rounded(.up)
    }

    override func mouseDown(with event: NSEvent) {
        onUse(self)
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        onUse(self)
        super.keyDown(with: event)
    }

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        if !isMeasuring { onChange(self) }
    }

    /// SwiftUI asks for a layout when it has something new to draw. The list
    /// lays out first, so it can measure the row and place it in the same frame.
    override var needsLayout: Bool {
        didSet { if needsLayout, !isMeasuring { onChange(self) } }
    }
}

/// Shown only while the reader is away from the end.
struct JumpToLatestButton: View {
    @ObservedObject var follower: TranscriptFollower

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
