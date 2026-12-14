//
//  RunSourcedTextView.swift
//  burin
//
//  One request text field, fragment by fragment: template text is tinted and
//  editable into the run's staged change set, filled-in values are underlined
//  pills, unmapped text is muted, and every fragment says where it came from
//  on hover and at the insertion point. Command-click opens the source.
//

import AppKit
import BurinCore
import Foundation
import SwiftUI

/// One fragment as the text view shows it.
struct RunTextFragment: Equatable {
    let run: RunSourcedRun
    let provenance: RunFragmentProvenance
    /// The staged replacement, when this template text was edited.
    let staged: String?

    var shownText: String { staged ?? run.text }
}

struct RunSourcedTextView: NSViewRepresentable {
    let fragments: [RunTextFragment]
    /// Changes when the view must reload from `fragments` (a different call, or a discard).
    let contentKey: String
    let onEdit: (_ fragment: Int, _ text: String) -> Void
    let onOpenSource: (_ fragment: Int) -> Void
    let onCaret: (_ fragment: Int?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FragmentTextView {
        let view = FragmentTextView()
        view.isEditable = true
        view.isSelectable = true
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 8, height: 8)
        // SwiftUI owns the frame. A text view that resizes itself moves its own
        // origin outside the box SwiftUI gave it, and its container then tracks
        // whatever width that frame had, which drew a long prompt blank.
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize.height = .greatestFiniteMagnitude
        if let storage = view.textStorage, let container = view.textContainer {
            context.coordinator.attachMeasuring(to: storage, padding: container.lineFragmentPadding)
        }
        view.delegate = context.coordinator
        view.onCommandClick = { [weak coordinator = context.coordinator, weak view] index in
            coordinator?.openSource(at: index, in: view?.textStorage)
        }
        view.setAccessibilityHelp(
            "Prompt text. Plain text comes from a prompt file and can be edited; dimmed text can't. Underlined text "
                + "was filled in when the prompt rendered. Move the insertion point into text to hear where it came from."
        )
        context.coordinator.reload(view)
        return view
    }

    func updateNSView(_ view: FragmentTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if coordinator.loadedKey != contentKey { coordinator.reload(view) }
    }

    /// Measures on a layout of its own over the same text, so a proposal never
    /// touches the live view's container or frame.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: FragmentTextView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 480
        let inset = view.textContainerInset
        let height = context.coordinator.measuredHeight(width: max(40, width - inset.width * 2)) + inset.height * 2
        return CGSize(width: width, height: ceil(height))
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RunSourcedTextView
        var loadedKey: String?
        private var isReloading = false
        private let measuringLayout = NSLayoutManager()
        private let measuringContainer = NSTextContainer(size: .zero)

        init(_ parent: RunSourcedTextView) { self.parent = parent }

        func attachMeasuring(to storage: NSTextStorage, padding: CGFloat) {
            measuringContainer.lineFragmentPadding = padding
            measuringLayout.addTextContainer(measuringContainer)
            storage.addLayoutManager(measuringLayout)
        }

        func measuredHeight(width: CGFloat) -> CGFloat {
            measuringContainer.size = NSSize(width: width, height: .greatestFiniteMagnitude)
            measuringLayout.ensureLayout(for: measuringContainer)
            return measuringLayout.usedRect(for: measuringContainer).height
        }

        func reload(_ view: NSTextView) {
            loadedKey = parent.contentKey
            let text = NSMutableAttributedString()
            for (index, fragment) in parent.fragments.enumerated() {
                text.append(NSAttributedString(string: fragment.shownText, attributes: attributes(for: index)))
            }
            // Loading text moves the selection but isn't a caret move, and it runs
            // inside a SwiftUI update, where reporting one would publish mid-update.
            isReloading = true
            view.textStorage?.setAttributedString(text)
            isReloading = false
            view.undoManager?.removeAllActions()
        }

        func attributes(for index: Int) -> [NSAttributedString.Key: Any] {
            let fragment = parent.fragments[index]
            var attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .fragmentIndex: index,
                .toolTip: tooltip(for: fragment)
            ]
            // No per-line highlight: editable text is plain, read-only text is dimmed,
            // and the block around the text carries the edited tint.
            switch fragment.provenance.kind {
            case .templateText:
                attributes[.foregroundColor] = NSColor.labelColor
            case .filledIn:
                attributes[.foregroundColor] = NSColor.labelColor
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attributes[.underlineColor] = NSColor.systemOrange
            case .unmapped, .ambiguous:
                attributes[.foregroundColor] = NSColor.secondaryLabelColor
            }
            return attributes
        }

        private func tooltip(for fragment: RunTextFragment) -> String {
            guard let staged = fragment.staged else { return fragment.provenance.detail }
            return String(localized: "Edited, not kept yet. \(fragment.provenance.location ?? "")\nRecorded: \(fragment.run.text)\nNow: \(staged)")
        }

        /// The fragment an edit may change: the one holding `range`, when it is template text.
        private func editableFragment(for range: NSRange, in storage: NSTextStorage) -> (index: Int, range: NSRange)? {
            let probe = range.length == 0 && range.location > 0 ? range.location - 1 : range.location
            guard probe < storage.length else { return nil }
            var effective = NSRange()
            guard let index = storage.attribute(.fragmentIndex, at: probe, effectiveRange: &effective) as? Int,
                  parent.fragments.indices.contains(index), parent.fragments[index].provenance.isEditable,
                  NSLocationInRange(range.location, NSRange(location: effective.location, length: effective.length + 1)),
                  NSMaxRange(range) <= NSMaxRange(effective) else { return nil }
            return (index, effective)
        }

        func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
            guard let storage = view.textStorage else { return false }
            guard let target = editableFragment(for: range, in: storage) else {
                // Read-only text: beep, and say why at the insertion point.
                NSSound.beep()
                if let index = fragmentIndex(at: range.location, in: storage) { parent.onCaret(index) }
                return false
            }
            // An edit that would empty the fragment leaves nothing to anchor its text to.
            if text?.isEmpty == true, range.length >= target.range.length { NSSound.beep(); return false }
            view.typingAttributes = attributes(for: target.index)
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, let storage = view.textStorage else { return }
            var texts: [Int: String] = [:]
            var ranges: [Int: [NSRange]] = [:]
            storage.enumerateAttribute(.fragmentIndex, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                guard let index = value as? Int else { return }
                texts[index, default: ""] += storage.attributedSubstring(from: range).string
                ranges[index, default: []].append(range)
            }
            for (index, fragment) in parent.fragments.enumerated() where fragment.provenance.isEditable {
                let now = texts[index] ?? ""
                let edited = now != fragment.run.text
                for range in ranges[index] ?? [] {
                    let shown = RunTextFragment(run: fragment.run, provenance: fragment.provenance, staged: edited ? now : nil)
                    storage.addAttribute(.toolTip, value: tooltip(for: shown), range: range)
                }
                if now != fragment.shownText { parent.onEdit(index, now) }
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isReloading, let view = notification.object as? NSTextView, let storage = view.textStorage else { return }
            parent.onCaret(fragmentIndex(at: view.selectedRange().location, in: storage))
        }

        func openSource(at characterIndex: Int, in storage: NSTextStorage?) {
            guard let storage, let index = fragmentIndex(at: characterIndex, in: storage) else { return }
            parent.onOpenSource(index)
        }

        private func fragmentIndex(at location: Int, in storage: NSTextStorage) -> Int? {
            guard storage.length > 0 else { return nil }
            return storage.attribute(.fragmentIndex, at: min(location, storage.length - 1), effectiveRange: nil) as? Int
        }
    }
}

final class FragmentTextView: NSTextView {
    var onCommandClick: ((Int) -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let point = convert(event.locationInWindow, from: nil)
            onCommandClick?(characterIndexForInsertion(at: point))
            return
        }
        super.mouseDown(with: event)
    }
}

private extension NSAttributedString.Key {
    static let fragmentIndex = NSAttributedString.Key("burin.studio.fragmentIndex")
}
