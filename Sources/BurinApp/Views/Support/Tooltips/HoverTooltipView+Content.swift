//
//  HoverTooltipView+Content.swift
//  burin
//
// Tooltip content views: diagnostic rendering, documentation display
//

import SwiftUI
import AppKit
import BurinCore

// MARK: - NSView-based Hover Tooltip

class HoverTooltipNSView: NSView {
    let content: HoverTooltipContent
    private let maxWidth: CGFloat = 450
    private let padding: CGFloat = 10

    /// Callback when a link is clicked (symbol name to navigate to)
    var onLinkClick: ((String) -> Void)?

    init(content: HoverTooltipContent) {
        self.content = content
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setupAppearance()
        buildContent()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupAppearance() {
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        layer?.borderColor = HoverTooltipPalette.border.cgColor
        layer?.backgroundColor = HoverTooltipPalette.background.cgColor
        shadow = NSShadow()
        shadow?.shadowColor = HoverTooltipPalette.shadow
        shadow?.shadowBlurRadius = 8
        shadow?.shadowOffset = NSSize(width: 0, height: -2)
    }

    private func buildContent() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let contentWidth = maxWidth - padding * 2

        // Deprecation warning banner (if deprecated)
        if content.isDeprecated {
            let depBanner = makeDeprecationBanner()
            stack.addArrangedSubview(depBanner)
            NSLayoutConstraint.activate([
                depBanner.widthAnchor.constraint(equalToConstant: contentWidth)
            ])
        }

        // Symbol name header
        if !content.symbolName.isEmpty {
            let nameAttr = NSMutableAttributedString(
                string: content.symbolName,
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .bold),
                    .foregroundColor: HoverTooltipPalette.primaryText
                ]
            )
            if content.isDeprecated {
                nameAttr.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue,
                                      range: NSRange(location: 0, length: nameAttr.length))
                nameAttr.addAttribute(.strikethroughColor, value: NSColor.systemOrange,
                                      range: NSRange(location: 0, length: nameAttr.length))
            }
            let nameLabel = NSTextField(labelWithAttributedString: nameAttr)
            nameLabel.maximumNumberOfLines = 1
            nameLabel.lineBreakMode = .byTruncatingTail
            stack.addArrangedSubview(nameLabel)
        }

        for section in content.sections {
            addSectionView(section, to: stack, contentWidth: contentWidth)
        }

        addSubview(stack)

        let bottomConstraint = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            bottomConstraint,
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth)
        ])
    }

    // MARK: - Section builders

    func makeSectionHeader(_ title: String) -> NSTextField {
        let header = NSTextField(labelWithString: title)
        header.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        header.textColor = HoverTooltipPalette.secondaryText
        return header
    }

    private func makeDeprecationBanner() -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.12).cgColor
        container.layer?.cornerRadius = 4

        let icon = NSTextField(labelWithString: "Deprecated")
        icon.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        icon.textColor = .systemOrange
        icon.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(icon)

        container.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            icon.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            icon.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
            icon.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -6),
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: 20)
        ])

        return container
    }

    func makeParameterListView(_ params: [HoverTooltipContent.ParameterDoc], width: CGFloat) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3

        let header = makeSectionHeader("Parameters")
        stack.addArrangedSubview(header)

        for param in params {
            let paramStr = NSMutableAttributedString()

            // Parameter name in bold monospace
            paramStr.append(NSAttributedString(string: param.name, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold),
                .foregroundColor: HoverTooltipPalette.primaryText
            ]))

            // Type in dimmed monospace
            if let type = param.type {
                paramStr.append(NSAttributedString(string: ": ", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: HoverTooltipPalette.secondaryText
                ]))
                paramStr.append(NSAttributedString(string: type, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: HoverTooltipPalette.accent
                ]))
            }

            // Description
            if !param.description.isEmpty {
                paramStr.append(NSAttributedString(string: " — " + param.description, attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: HoverTooltipPalette.secondaryText
                ]))
            }

            let field = NSTextField(labelWithAttributedString: paramStr)
            field.maximumNumberOfLines = 0
            field.preferredMaxLayoutWidth = width - 12
            field.translatesAutoresizingMaskIntoConstraints = false

            // Indent parameters slightly
            let wrapper = NSView()
            wrapper.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 12),
                field.topAnchor.constraint(equalTo: wrapper.topAnchor),
                field.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
                field.trailingAnchor.constraint(lessThanOrEqualTo: wrapper.trailingAnchor)
            ])
            stack.addArrangedSubview(wrapper)
        }

        return stack
    }

    func makeReturnTypeView(type: String?, description: String, width: CGFloat) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2

        let header = makeSectionHeader("Returns")
        stack.addArrangedSubview(header)

        let returnStr = NSMutableAttributedString()
        if let type = type {
            returnStr.append(NSAttributedString(string: type, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: HoverTooltipPalette.accent
            ]))
            if !description.isEmpty {
                returnStr.append(NSAttributedString(string: " — ", attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: HoverTooltipPalette.secondaryText
                ]))
            }
        }
        if !description.isEmpty {
            returnStr.append(NSAttributedString(string: description, attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: HoverTooltipPalette.secondaryText
            ]))
        }

        let field = NSTextField(labelWithAttributedString: returnStr)
        field.maximumNumberOfLines = 0
        field.preferredMaxLayoutWidth = width - 12

        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        field.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 12),
            field.topAnchor.constraint(equalTo: wrapper.topAnchor),
            field.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            field.trailingAnchor.constraint(lessThanOrEqualTo: wrapper.trailingAnchor)
        ])
        stack.addArrangedSubview(wrapper)
        return stack
    }

    func makeThrowsView(_ description: String, width: CGFloat) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2

        let header = makeSectionHeader("Throws")
        stack.addArrangedSubview(header)

        let field = NSTextField(labelWithAttributedString:
            HoverMarkdownParser.attributedString(from: description, fontSize: 11, isCode: false))
        field.maximumNumberOfLines = 0
        field.preferredMaxLayoutWidth = width - 12

        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        field.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 12),
            field.topAnchor.constraint(equalTo: wrapper.topAnchor),
            field.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            field.trailingAnchor.constraint(lessThanOrEqualTo: wrapper.trailingAnchor)
        ])
        stack.addArrangedSubview(wrapper)
        return stack
    }

    func makeLinkField(_ ref: String, width: CGFloat) -> NSView {
        let linkStr = NSMutableAttributedString(string: ref, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ])

        let field = NSTextField(labelWithAttributedString: linkStr)
        field.maximumNumberOfLines = 1
        field.allowsEditingTextAttributes = true
        field.isSelectable = true

        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        field.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 12),
            field.topAnchor.constraint(equalTo: wrapper.topAnchor),
            field.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            field.trailingAnchor.constraint(lessThanOrEqualTo: wrapper.trailingAnchor)
        ])
        return wrapper
    }

    override var intrinsicContentSize: NSSize {
        layoutSubtreeIfNeeded()
        var width: CGFloat = 0
        var height: CGFloat = 0
        for sub in subviews {
            let s = sub.frame.size
            width = max(width, s.width)
            height += s.height
        }
        return NSSize(
            width: min(max(width, 100), maxWidth),
            height: min(max(height, 30), 350)
        )
    }
}

// MARK: - Hover Tooltip Window

class HoverTooltipWindow: NSPanel {
    static var current: HoverTooltipWindow?
    /// Asked for with a key, so letting go of Command must not close it.
    private(set) var isAtCaret = false

    init(content: HoverTooltipContent, at point: NSPoint, in parentWindow: NSWindow) {
        super.init(
            contentRect: NSRect(origin: point, size: NSSize(width: 450, height: 200)),
            styleMask: [.nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        isFloatingPanel = true
        level = .floating
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = true
        acceptsMouseMovedEvents = true

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let tooltipView = HoverTooltipNSView(content: content)
        scrollView.documentView = tooltipView

        contentView = scrollView

        // Size the window to content
        let contentSize = tooltipView.intrinsicContentSize
        let width = min(contentSize.width + 16, 450)
        let height = min(contentSize.height + 16, 350)

        // Position above the hover point
        let origin = NSPoint(x: point.x, y: point.y + 4)
        setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)

        // Ensure window stays on screen
        if let screen = parentWindow.screen {
            var frame = self.frame
            if frame.maxX > screen.visibleFrame.maxX {
                frame.origin.x = screen.visibleFrame.maxX - frame.width
            }
            if frame.maxY > screen.visibleFrame.maxY {
                frame.origin.y = point.y - frame.height - 4
            }
            if frame.minX < screen.visibleFrame.minX {
                frame.origin.x = screen.visibleFrame.minX
            }
            setFrame(frame, display: true)
        }

        parentWindow.addChildWindow(self, ordered: .above)
    }

    func containsScreenPoint(_ point: NSPoint, margin: CGFloat = 0) -> Bool {
        frame.insetBy(dx: -margin, dy: -margin).contains(point)
    }

    static func show(markdown: String, at point: NSPoint, in parentWindow: NSWindow, language: String? = nil) {
        show(HoverMarkdownParser.parse(markdown, language: language), at: point, in: parentWindow)
    }

    private static func show(_ content: HoverTooltipContent, at point: NSPoint, in parentWindow: NSWindow) {
        dismiss()
        guard !content.sections.isEmpty else { return }
        current = HoverTooltipWindow(content: content, at: point, in: parentWindow)
        current?.orderFront(nil)
    }

    /// What a command found out, at the caret of the editor in use.
    static func showAtCaret(_ content: HoverTooltipContent, of textView: NSTextView? = nil) {
        guard let textView = textView ?? NSApp.keyWindow.flatMap(editor(in:)),
              let window = textView.window else { return }
        let caret = textView.firstRect(forCharacterRange: textView.selectedRange(), actualRange: nil)
        // The caret may be scrolled out of sight.
        let text = window.convertToScreen(textView.convert(textView.visibleRect, to: nil))
        show(content, at: NSPoint(
            x: min(max(caret.minX, text.minX), text.maxX), y: min(max(caret.maxY, text.minY), text.maxY)
        ), in: window)
        current?.isAtCaret = true
    }

    /// The editor with the keyboard. After a command from the palette or the
    /// menus none may have it: then the half last used, or else any on screen.
    static func editor(in window: NSWindow) -> NSTextView? {
        func search(_ view: NSView) -> [NativeEditorTextView] {
            (view as? NativeEditorTextView).map { [$0] } ?? view.subviews.flatMap(search)
        }
        if let editor = window.firstResponder as? NativeEditorTextView { return editor }
        let editors = window.contentView.map(search) ?? []
        return editors.first { $0.editorCoordinator?.isFocusedPane == true } ?? editors.first
    }

    /// One line that closes by itself, or earlier at the next key. A beep when
    /// there is no editor to show it in.
    static func showAnswer(_ answer: String, of textView: NSTextView? = nil) {
        dismiss()
        showAtCaret(HoverTooltipContent(symbolName: "", sections: [.documentation(answer)]), of: textView)
        BurinAccessibilityAnnouncementCenter.announce(answer)
        guard let shown = current else { return NSSound.beep() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if shown === current { dismiss() }
        }
    }

    /// Leaves a box alone that another window is showing.
    static func dismiss(in parentWindow: NSWindow) {
        if current?.parent === parentWindow { dismiss() }
    }

    static func dismiss() {
        if let window = current {
            window.orderOut(nil)
            window.parent?.removeChildWindow(window)
            current = nil
        }
    }
}
