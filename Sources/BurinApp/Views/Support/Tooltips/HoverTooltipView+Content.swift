//
//  HoverTooltipView+Content.swift
//  burin
//
//  The box the editor shows beside the pointer, and how a type and its
//  documentation read in it.
//

import AppKit
import BurinCore

// MARK: - Text

extension HoverTooltipContent {
    /// Everything in one text, so that it is laid out, scrolled and read aloud as one.
    @MainActor
    func text(isDark: Bool) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let zoom = BurinZoom.shared
        func add(_ part: NSAttributedString, indent: CGFloat = 0, gap: CGFloat = 6) {
            if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
            let start = text.length
            text.append(part)
            let paragraph = NSMutableParagraphStyle()
            (paragraph.firstLineHeadIndent, paragraph.headIndent) = (zoom.size(indent), zoom.size(indent))
            paragraph.lineSpacing = zoom.size(2)
            let whole = NSRange(location: start, length: text.length - start)
            text.addAttribute(.paragraphStyle, value: paragraph, range: whole)
            let first = paragraph.mutableCopy() as? NSMutableParagraphStyle ?? paragraph
            first.paragraphSpacingBefore = start == 0 ? 0 : zoom.size(gap)
            text.addAttribute(
                .paragraphStyle, value: first,
                range: NSIntersectionRange((text.string as NSString).paragraphRange(for: NSRange(location: start, length: 0)), whole)
            )
        }
        func plain(
            _ string: String, _ color: NSColor = HoverTooltipPalette.primaryText,
            weight: NSFont.Weight = .regular, isCode: Bool = false, size: CGFloat = BurinFontSize.label
        ) -> NSMutableAttributedString {
            let size = zoom.size(size)
            return NSMutableAttributedString(string: string, attributes: [
                .font: isCode ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight),
                .foregroundColor: color
            ])
        }
        func addHeader(_ title: String) {
            add(plain(title, HoverTooltipPalette.secondaryText, weight: .semibold, size: BurinFontSize.caption))
        }
        func addProse(_ markdown: String, _ color: NSColor? = nil, indent: CGFloat = 0) {
            let prose = NSMutableAttributedString(
                attributedString: HoverMarkdownParser.attributedString(from: markdown, fontSize: zoom.size(BurinFontSize.label)))
            if let color { prose.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: prose.length)) }
            add(prose, indent: indent)
        }
        func addCode(_ code: String, _ language: String?) {
            add(MultiLanguageHighlighter().getAttributedString(
                for: code, language: Self.fullName(ofLanguage: language ?? ""),
                colors: ThemeManager.shared.builtInColors(for: isDark ? .dark : .light), fontSize: zoom.size(BurinFontSize.label)
            ))
        }
        /// `name: type — description`, with whichever of them there are.
        func addEntry(name: String?, type: String?, description: String) {
            let entry = plain(name ?? "", weight: .bold, isCode: true)
            if let type {
                if name != nil { entry.append(plain(": ", HoverTooltipPalette.secondaryText, isCode: true)) }
                entry.append(plain(type, HoverTooltipPalette.accent, isCode: true))
            }
            if !description.isEmpty {
                entry.append(plain((entry.length > 0 ? " — " : "") + description, HoverTooltipPalette.secondaryText))
            }
            add(entry, indent: 12, gap: 3)
        }

        if isDeprecated { add(plain("Deprecated", .systemOrange, weight: .semibold, size: BurinFontSize.caption)) }
        if !symbolName.isEmpty {
            let name = plain(symbolName, weight: .bold, isCode: true, size: BurinFontSize.body)
            if isDeprecated {
                name.addAttributes(
                    [.strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: NSColor.systemOrange],
                    range: NSRange(location: 0, length: name.length)
                )
            }
            add(name)
        }
        for section in sections {
            switch section {
            case .codeSignature(let code): addCode(code, sourceLanguage)
            case .codeBlock(let language, let code): addCode(code, language)
            case .documentation(let prose): addProse(prose)
            case .separator: break
            case .parameterList(let parameters):
                addHeader("Parameters")
                for one in parameters { addEntry(name: one.name, type: one.type, description: one.description) }
            case .returnType(let type, let description):
                addHeader("Returns")
                addEntry(name: nil, type: type, description: description)
            case .example(let code):
                addHeader("Example")
                addCode(code, sourceLanguage)
            case .deprecation(let message):
                if message != "This symbol is deprecated." { addProse(message, .systemOrange) }
            case .seeAlso(let names):
                addHeader("See also")
                for name in names { add(plain(name, isCode: true), indent: 12, gap: 3) }
            case .throwsDoc(let description):
                addHeader("Throws")
                addProse(description, indent: 12)
            }
        }
        return text
    }

    private static func fullName(ofLanguage language: String) -> String {
        let name = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let short = [
            "": "text", "ts": "typescript", "js": "javascript", "py": "python", "rb": "ruby",
            "sh": "bash", "shell": "bash", "zsh": "bash", "objc": "objective-c"
        ]
        return short[name] ?? name
    }
}

// MARK: - Window

/// The one box the editor shows beside the pointer: a type and its
/// documentation, or a variable's value while a program is paused.
class HoverTooltipWindow: NSPanel {
    static var current: HoverTooltipWindow?
    /// Asked for with a key, so letting go of Command must not close it.
    private(set) var isAtCaret = false
    let showsValue: Bool

    /// As large as `text` up to `largest`, where it scrolls. Opens above
    /// `anchor`, which is on screen, or below it where the screen ends.
    private init(
        _ text: NSAttributedString, largest: NSSize, showsValue: Bool, beside anchor: NSRect, in parentWindow: NSWindow
    ) {
        self.showsValue = showsValue
        // Before the scroll view has the text view: macOS 26 changes its `minSize` there.
        let (view, size) = HoverTooltipWindow.textView(text, largest: largest)
        super.init(
            contentRect: NSRect(origin: NSPoint(x: anchor.minX, y: anchor.maxY), size: size),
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
        becomesKeyOnlyIfNeeded = true

        let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.documentView = view
        // A scroll view does not keep a background and border set on its own layer.
        let box = NSView(frame: scrollView.frame)
        box.addSubview(scrollView)
        contentView = box
        box.wantsLayer = true
        box.layer?.cornerRadius = BurinCornerRadius.base
        box.layer?.masksToBounds = true
        box.layer?.borderWidth = 1
        box.layer?.borderColor = HoverTooltipPalette.border.cgColor
        box.layer?.backgroundColor = HoverTooltipPalette.background.cgColor

        if let visible = parentWindow.screen?.visibleFrame {
            var origin = frame.origin
            if frame.maxY > visible.maxY { origin.y = anchor.minY - frame.height }
            origin.x = max(min(origin.x, visible.maxX - frame.width), visible.minX)
            setFrameOrigin(origin)
        }

        parentWindow.addChildWindow(self, ordered: .above)
        orderFront(nil)
    }

    /// So that selected text can be copied.
    override var canBecomeKey: Bool { true }

    func containsScreenPoint(_ point: NSPoint, margin: CGFloat = 0) -> Bool {
        frame.insetBy(dx: -margin, dy: -margin).contains(point)
    }

    static func show(markdown: String, at point: NSPoint, in parentWindow: NSWindow, language: String? = nil) {
        // Whichever answer comes first, a value is what the reader wants.
        if let current, current.showsValue, current.isVisible, current.parent === parentWindow { return }
        show(HoverMarkdownParser.parse(markdown, language: language), at: point, in: parentWindow)
    }

    private static func show(_ content: HoverTooltipContent, at point: NSPoint, in parentWindow: NSWindow) {
        dismiss()
        guard !content.sections.isEmpty else { return }
        let isDark = parentWindow.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let largest = NSSize(width: BurinZoom.shared.size(450), height: BurinZoom.shared.size(350))
        current = HoverTooltipWindow(
            content.text(isDark: isDark), largest: largest, showsValue: false,
            beside: NSRect(x: point.x, y: point.y - 4, width: 0, height: 8), in: parentWindow
        )
    }

    static func show(value: NSAttributedString, largest: NSSize, beside word: NSRect, in parentWindow: NSWindow) {
        dismiss()
        current = HoverTooltipWindow(value, largest: largest, showsValue: true, beside: word, in: parentWindow)
    }

    private static func textView(_ text: NSAttributedString, largest: NSSize) -> (view: NSTextView, seen: NSSize) {
        let inset = NSSize(width: BurinZoom.shared.size(10), height: BurinZoom.shared.size(8))
        let room = NSRect(x: 0, y: 0, width: largest.width - inset.width * 2, height: largest.height)
        let view = NSTextView(usingTextLayoutManager: false)
        guard let layout = view.layoutManager, let container = view.textContainer else { return (view, largest) }
        view.textStorage?.setAttributedString(text)
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        container.size = NSSize(width: room.width, height: .greatestFiniteMagnitude)
        // A large value is laid out only as far as it is seen.
        layout.allowsNonContiguousLayout = true
        // `usedRect(for:)` is as wide as the container with this kind of layout.
        layout.ensureLayout(forBoundingRect: room, in: container)
        var used = NSRect.zero
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(forBoundingRect: room, in: container)) { _, line, _, _, _ in
            used = used.union(line)
        }
        let size = NSSize(
            width: min(ceil(used.maxX) + inset.width * 2, largest.width),
            height: min(ceil(used.maxY) + inset.height * 2, largest.height)
        )
        view.isEditable = false
        view.drawsBackground = false
        view.textContainerInset = inset
        view.minSize = size
        view.maxSize = NSSize(width: size.width, height: .greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.setFrameSize(size)
        view.sizeToFit()
        return (view, size)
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
