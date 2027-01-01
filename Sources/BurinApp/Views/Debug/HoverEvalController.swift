//
//  HoverEvalController.swift
//  burin
//
//  Hover-to-evaluate for the native editor: when the debugger is paused on
//  a `.harn` file, hovering an identifier shows a popover with its live
//  value. The controller owns the NSTrackingArea, debounce timer, and
//  popover, and is attached to a single NSTextView. It is a no-op when
//  `DebugManager.shared.isPaused` is false.
//

import AppKit
import SwiftUI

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
    private let popover = NSPopover()
    private var lastIdentifier: String?

    init(textView: NSTextView) {
        self.textView = textView
        super.init()
        popover.behavior = .transient
        popover.animates = false
        installTrackingArea()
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
            cancel()
            return
        }
        let location = textView.convert(event.locationInWindow, from: nil)
        scheduleHover(at: location)
    }

    override func mouseExited(with _: NSEvent) { cancel() }

    private func scheduleHover(at location: NSPoint) {
        debounceTimer?.invalidate()
        debounceTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.fireHover(at: location) }
        }
    }

    private func cancel() {
        debounceTimer?.invalidate()
        debounceTimer = nil
        if popover.isShown { popover.performClose(nil) }
        lastIdentifier = nil
    }

    private func fireHover(at location: NSPoint) {
        guard let textView,
              let identifier = identifier(at: location, in: textView)
        else {
            popover.performClose(nil)
            return
        }
        if identifier == lastIdentifier, popover.isShown { return }
        lastIdentifier = identifier

        Task { @MainActor in
            guard DebugManager.shared.isPaused else { return }
            // Prefer the already-fetched local: DAP `evaluate` on Harn
            // returns the source declaration (`let chat_kind: unknown`)
            // rather than the runtime value. The scopes/variables path
            // that feeds the Locals sidebar has the real value + type, so
            // match identifier against those first and only fall back to
            // `evaluate` for expressions that aren't in any scope.
            if let hit = lookupInScopes(identifier: identifier) {
                present(identifier: identifier, value: hit.display, anchor: location, in: textView)
                return
            }
            let result = await DebugManager.shared.evaluate(
                expression: identifier,
                context: "hover"
            )
            guard DebugManager.shared.isPaused, let value = result else { return }
            if value.hasPrefix("Cannot evaluate") || value.hasPrefix("Error:") {
                return
            }
            present(identifier: identifier, value: value, anchor: location, in: textView)
        }
    }

    private func lookupInScopes(identifier: String) -> (display: String, type: String?)? {
        for (_, vars) in DebugManager.shared.variables {
            if let match = vars.first(where: { $0.name == identifier }) {
                let display: String
                if let type = match.type, !type.isEmpty {
                    display = "\(match.value)  : \(type)"
                } else {
                    display = match.value
                }
                return (display, match.type)
            }
        }
        return nil
    }

    private func identifier(at point: NSPoint, in textView: NSTextView) -> String? {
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
        guard charIndex < nsString.length else { return nil }
        var start = charIndex
        var end = charIndex
        while start > 0, isIdentifierChar(nsString.character(at: start - 1)) {
            start -= 1
        }
        while end < nsString.length, isIdentifierChar(nsString.character(at: end)) {
            end += 1
        }
        guard end > start else { return nil }
        let word = nsString.substring(with: NSRange(location: start, length: end - start))
        guard let first = word.first, first.isLetter || first == "_" else { return nil }
        return word
    }

    private func isIdentifierChar(_ unichar: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unichar) else { return false }
        let char = Character(scalar)
        return char.isLetter || char.isNumber || char == "_"
    }

    private func present(identifier: String, value: String, anchor: NSPoint, in textView: NSTextView) {
        let viewModel = HoverEvalViewModel(identifier: identifier, value: value)
        let host = NSHostingController(rootView: HoverEvalPopover(model: viewModel))
        popover.contentViewController = host
        let anchorRect = NSRect(x: anchor.x, y: anchor.y, width: 1, height: 1)
        popover.show(relativeTo: anchorRect, of: textView, preferredEdge: .maxY)
    }
}

private struct HoverEvalViewModel {
    let identifier: String
    let value: String
}

private struct HoverEvalPopover: View {
    let model: HoverEvalViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.identifier)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
            Divider()
            ScrollView {
                Text(model.value)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: 360, maxHeight: 220)
        }
        .padding(8)
    }
}
