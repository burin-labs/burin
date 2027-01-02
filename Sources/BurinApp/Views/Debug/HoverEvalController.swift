//
//  HoverEvalController.swift
//  burin
//
//  Hover-to-evaluate for the native editor: when the debugger is paused on
//  a `.harn` file, hovering an identifier shows its live value in the
//  editor's tooltip window. The controller owns the NSTrackingArea and
//  debounce timer, and is attached to a single NSTextView. It is a no-op
//  when `DebugManager.shared.isPaused` is false.
//

import AppKit
import Combine
import LSPClient

/// A responder because macOS sends a tracking area's owner the methods of
/// `NSResponder` by name. An owner without them raises an error at every event,
/// which also ends an alert that opens under the pointer.
@MainActor
final class HoverEvalController: NSResponder {
    private weak var textView: NSTextView?
    private var trackingArea: NSTrackingArea?
    // `nonisolated(unsafe)`: written only on the main actor; also read in
    // `deinit`, which has exclusive access to the dying instance.
    private nonisolated(unsafe) var debounceTimer: Timer?
    /// The word under the pointer whose value is shown or being looked up.
    private var hovered: NSRange?
    private var lookup: Task<Void, Never>?
    private weak var tooltip: HoverTooltipWindow?
    private var pauses: AnyCancellable?
    private let evaluate: @MainActor (String) async -> String?

    init(
        textView: NSTextView,
        evaluate: @escaping @MainActor (String) async -> String? = {
            await DebugManager.shared.evaluate(expression: $0, context: "hover")
        }
    ) {
        self.textView = textView
        self.evaluate = evaluate
        super.init()
        installTrackingArea()
        // A step or a resume makes the value that is showing out of date.
        pauses = DebugManager.shared.$isPaused.dropFirst().sink { [weak self] _ in self?.close() }
    }

    required init?(coder: NSCoder) { nil }

    // Plain (nonisolated) deinit on purpose: an `isolated`-annotated deinit aborts on
    // pre-macOS-26 Swift runtimes when the last release happens in a
    // synchronous context (swiftlang/swift#85663).
    deinit {
        debounceTimer?.invalidate()
    }

    func updateTrackingArea() { installTrackingArea() }

    private func installTrackingArea() {
        guard let textView else { return }
        if let existing = trackingArea {
            textView.removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: textView.bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        textView.addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard DebugManager.shared.isPaused, let textView else {
            close()
            return
        }
        pointerMoved(to: textView.convert(event.locationInWindow, from: nil))
    }

    /// The pointer also leaves the editor when it moves onto the value, to
    /// scroll or copy it. The editor then closes it once the pointer leaves.
    override func mouseExited(with _: NSEvent) {
        if isShowing, tooltip?.containsScreenPoint(NSEvent.mouseLocation) == true { return }
        close()
    }

    private var isShowing: Bool { tooltip != nil && tooltip === HoverTooltipWindow.current }

    func pointerMoved(to location: NSPoint) {
        guard let textView, let word = word(at: location, in: textView) else {
            close()
            return
        }
        if word == hovered, isShowing || lookup != nil { return }
        close()
        hovered = word
        closeWhenThePlaceChanges()
        debounceTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.look(up: word) }
        }
    }

    /// Takes the value away, or the question about it.
    @objc func close() {
        guard hovered != nil else { return }
        debounceTimer?.invalidate()
        debounceTimer = nil
        lookup?.cancel()
        lookup = nil
        hovered = nil
        NotificationCenter.default.removeObserver(self)
        if isShowing { HoverTooltipWindow.dismiss() }
    }

    /// The value belongs to one word, in one place on screen.
    private func closeWhenThePlaceChanges() {
        let changes: [(Selector, Notification.Name, AnyObject?)] = [
            (#selector(textChanged), NSTextStorage.didProcessEditingNotification, textView?.textStorage),
            (#selector(close), NSView.boundsDidChangeNotification, textView?.enclosingScrollView?.contentView),
            (#selector(close), NSWindow.willCloseNotification, textView?.window)
        ]
        for case let (selector, name, object?) in changes {
            NotificationCenter.default.addObserver(self, selector: selector, name: name, object: object)
        }
    }

    /// Colouring the text is no change to it.
    @objc private func textChanged(_ notification: Notification) {
        guard (notification.object as? NSTextStorage)?.editedMask.contains(.editedCharacters) == true else { return }
        close()
    }

    private func look(up word: NSRange) {
        guard let textView else { return }
        let identifier = (textView.string as NSString).substring(with: word)
        lookup = Task { [weak self, evaluate] in
            // Prefer the already-fetched local: DAP `evaluate` on Harn
            // returns the source declaration (`let chat_kind: unknown`)
            // rather than the runtime value. The scopes/variables path
            // that feeds the Locals sidebar has the real value + type, so
            // match identifier against those first and only fall back to
            // `evaluate` for expressions that aren't in any scope.
            let local = self?.lookupInScopes(identifier: identifier)
            var value = local?.value
            if value == nil { value = await evaluate(identifier) }
            guard !Task.isCancelled, let self else { return }
            self.lookup = nil
            guard DebugManager.shared.isPaused, let value,
                  !value.hasPrefix("Cannot evaluate"), !value.hasPrefix("Error:") else { return }
            self.present(identifier, type: local?.type, value: value, at: word)
        }
    }

    private func lookupInScopes(identifier: String) -> DAPVariable? {
        DebugManager.shared.variables.values.joined().first { $0.name == identifier }
    }

    private func word(at point: NSPoint, in textView: NSTextView) -> NSRange? {
        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else { return nil }
        let containerPoint = NSPoint(
            x: point.x - textView.textContainerOrigin.x,
            y: point.y - textView.textContainerOrigin.y
        )
        let glyphIndex = layoutManager.glyphIndex(for: containerPoint, in: textContainer)
        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1),
            in: textContainer
        )
        guard glyphRect.contains(containerPoint) else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        let nsString = textView.string as NSString
        // The end of a line and the space after a word are not part of it.
        guard charIndex < nsString.length, isIdentifierChar(nsString.character(at: charIndex)) else { return nil }
        var start = charIndex
        var end = charIndex
        while start > 0, isIdentifierChar(nsString.character(at: start - 1)) {
            start -= 1
        }
        while end < nsString.length, isIdentifierChar(nsString.character(at: end)) {
            end += 1
        }
        let word = NSRange(location: start, length: end - start)
        guard let first = nsString.substring(with: word).first, first.isLetter || first == "_" else { return nil }
        return word
    }

    private func isIdentifierChar(_ unichar: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unichar) else { return false }
        let char = Character(scalar)
        return char.isLetter || char.isNumber || char == "_"
    }

    private func present(_ identifier: String, type: String?, value: String, at word: NSRange) {
        guard let textView, let window = textView.window,
              let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        // The editor's size, so that the value follows its zoom.
        let size = textView.font?.pointSize ?? NSFont.systemFontSize
        let text = NSMutableAttributedString(string: identifier, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: .semibold),
            .foregroundColor: HoverTooltipPalette.secondaryText
        ])
        let plain = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        if let type, !type.isEmpty {
            text.append(NSAttributedString(string: ": \(type)", attributes: [
                .font: plain, .foregroundColor: HoverTooltipPalette.secondaryText
            ]))
        }
        text.append(NSAttributedString(string: "\n\(value)", attributes: [
            .font: plain, .foregroundColor: HoverTooltipPalette.primaryText
        ]))

        let glyphs = layoutManager.glyphRange(forCharacterRange: word, actualCharacterRange: nil)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        // All of the line stays in view.
        (rect.origin.y, rect.size.height) = (line.minY, line.height)
        let origin = textView.textContainerOrigin
        rect = textView.convert(rect.offsetBy(dx: origin.x, dy: origin.y), to: nil)
        HoverTooltipWindow.show(
            value: text, largest: NSSize(width: size * 30, height: size * 18),
            beside: window.convertToScreen(rect), in: window
        )
        tooltip = HoverTooltipWindow.current
    }
}
