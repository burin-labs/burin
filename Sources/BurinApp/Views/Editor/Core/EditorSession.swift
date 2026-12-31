//
//  EditorSession.swift
//  burin
//
//  What one open file needs whether or not it is on screen: its text, line
//  starts, syntax tree and undo history. Its document owns it, so it lasts as
//  long as the tab. Every pane showing the file attaches to the same session
//  and keeps only its own layout, colors, selection, scroll position and folds.
//

import AppKit
import LSPClient

@MainActor
final class EditorSession: NSObject {
    private(set) var storage = NSTextStorage()
    /// Line starts and native text of `storage`, updated by every edit to it:
    /// typing, paste, undo, and text set from the document.
    let lineIndex = EditorLineIndex()
    /// Shared with the minimap, so one parse tree serves the whole file.
    let highlighter = MultiLanguageHighlighter()
    private(set) lazy var undoManager: UndoManager = SessionUndoManager(session: self)

    /// The text the editor and the document last agreed on, or nil before the
    /// file was first shown. The storage can be ahead: characters an input
    /// method is still composing are not the document's yet.
    var documentText: String?
    /// While the storage takes a change made outside the editor.
    var isTakingOutsideChange = false

    private let attached = NSHashTable<NativeCodeEditorView.Coordinator>.weakObjects()
    private var editsWhileUndoing: [(range: NSRange, text: String)]?
    /// When the document last changed and its change was announced.
    private var announcedChange: Date?

    var panes: [NativeCodeEditorView.Coordinator] { attached.allObjects }

    /// The pane with the keyboard, if one has it.
    var focusedPane: NativeCodeEditorView.Coordinator? {
        let focused = panes.filter { $0.textView.map { $0.window?.firstResponder === $0 } ?? false }
        return focused.first { $0.textView?.window?.isKeyWindow == true } ?? focused.first
    }

    var composingPane: NativeCodeEditorView.Coordinator? {
        panes.first { $0.textView?.hasMarkedText() == true }
    }

    // MARK: - Panes

    /// A text view on this session's text, with a layout of its own.
    func makeTextView() -> NativeEditorTextView {
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        return NativeEditorTextView(frame: .zero, textContainer: container)
    }

    func attach(_ pane: NativeCodeEditorView.Coordinator) {
        guard let storage = pane.textView?.textStorage else { return }
        attached.add(pane)
        guard storage !== self.storage || storage.delegate == nil else { return }
        self.storage = storage
        storage.delegate = self
        lineIndex.rebuild(from: storage.mutableString)
    }

    /// Hidden text must not be laid out, so a pane that closes takes its layout
    /// manager with it.
    func detach(_ pane: NativeCodeEditorView.Coordinator) {
        attached.remove(pane)
        guard let textView = pane.textView else { return }
        textView.breakUndoCoalescing()
        if let layoutManager = textView.layoutManager { storage.removeLayoutManager(layoutManager) }
    }

    /// Restyles the whole text, once however many panes ask for it.
    func style(_ textView: NSTextView, font: NSFont, color: NSColor) {
        let current = storage.length > 0 ? storage.attributes(at: 0, effectiveRange: nil) : [:]
        let isNewFont = current[.font] as? NSFont != font
        let isNewColor = current[.foregroundColor] as? NSColor != color
        if isNewFont { keepingPlaces { textView.font = font } }
        if isNewColor { textView.textColor = color }
        textView.typingAttributes = [.font: font, .foregroundColor: color]
    }

    /// Runs a change to the text or its font with every pane still showing the
    /// lines it showed before.
    func keepingPlaces(_ change: () -> Void) {
        func keep(_ views: ArraySlice<NativeEditorDocumentView>) {
            guard let view = views.first else { return change() }
            view.keepingPlace { keep(views.dropFirst()) }
        }
        keep(panes.compactMap(\.documentView)[...])
    }

    /// True once for each change to the document, however many panes ask.
    func shouldAnnounce(changeAt date: Date) -> Bool {
        defer { announcedChange = date }
        return announcedChange != date
    }

    // MARK: - Undo

    /// AppKit makes every undo in the pane opened first. The caret and the
    /// scroll belong in the one the person is using.
    fileprivate func undoing(_ body: () -> Void) {
        guard let acting = storage.layoutManagers.first?.firstTextView,
              let focused = focusedPane?.textView, focused !== acting,
              let actingView = panes.first(where: { $0.textView === acting })?.documentView
        else { return body() }
        let before = acting.burinSelectedRanges
        editsWhileUndoing = []
        actingView.keepingPlace(body)
        let edits = editsWhileUndoing ?? []
        editsWhileUndoing = nil
        guard !edits.isEmpty else { return }
        let changed = acting.burinSelectedRanges
        acting.setBurinSelectedRanges(before.map { edits.reduce($0) { $0.moved(by: $1) } })
        focused.setBurinSelectedRanges(changed)
        focused.scrollRangeToVisible(focused.selectedRange())
    }
}

extension EditorSession: @preconcurrency NSTextStorageDelegate {
    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        lineIndex.applyEdit(editedRange: editedRange, changeInLength: delta, in: textStorage.mutableString)
        for pane in panes { pane.documentView?.textDidChange(in: editedRange, changeInLength: delta) }
        editsWhileUndoing?.append((
            NSRange(location: editedRange.location, length: editedRange.length - delta),
            textStorage.mutableString.substring(with: editedRange)
        ))
    }
}

private final class SessionUndoManager: UndoManager {
    private weak var session: EditorSession?

    init(session: EditorSession) {
        self.session = session
        super.init()
    }

    override func undo() {
        guard let session else { return super.undo() }
        session.undoing { super.undo() }
    }

    override func redo() {
        guard let session else { return super.redo() }
        session.undoing { super.redo() }
    }
}

extension NSRange {
    /// Where the same text is once `change` has been made.
    func moved(by change: (range: NSRange, text: String)) -> NSRange {
        let added = change.text.utf16.count
        func moved(_ position: Int) -> Int {
            if position <= change.range.location { return position }
            if position >= NSMaxRange(change.range) { return position + added - change.range.length }
            return min(position, change.range.location + added)
        }
        let start = moved(location)
        return NSRange(location: start, length: max(0, moved(NSMaxRange(self)) - start))
    }
}
