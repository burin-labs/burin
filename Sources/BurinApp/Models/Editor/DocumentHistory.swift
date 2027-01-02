//
//  DocumentHistory.swift
//  burin
//
//  One undo history for a document, whoever changed it: typing in any pane or
//  window, an agent, a formatter, the disk. Each step is the text before it,
//  so undoing always goes back the way the document came. A history in each
//  editor could not: one pane's steps would point at text another had moved.
//

import Foundation

@MainActor
final class DocumentHistory {
    /// What Undo and Redo use in every editor of the document.
    let undoManager = UndoManager()
    /// Gives the document back an older text, or a newer one when redoing.
    var restore: ((_ edit: (String) -> String) -> Void)?

    /// An edit at several carets. The texts show only the one stretch around all of them.
    struct SeveralCarets {
        /// Only put text in, without a new line, or only took text out.
        var isTyped = false, isDeleted = false
        var before: [NSRange]
        var after: [NSRange]
    }

    /// Those of the change being made, also while it is an undo or a redo.
    var carets: SeveralCarets?

    /// What replaced what, in UTF-8 offsets. Typing extends the last one.
    private final class Step {
        var start: Int
        var old: [UInt8]
        var new: [UInt8]
        var carets: SeveralCarets?

        init(start: Int, old: [UInt8], new: [UInt8]) {
            (self.start, self.old, self.new) = (start, old, new)
        }

        func undone(in text: String) -> String {
            var text = text
            return text.withUTF8 { bytes in
                var older: [UInt8] = []
                older.reserveCapacity(bytes.count - new.count + old.count)
                older += bytes[..<start]
                older += old
                older += bytes[(start + new.count)...]
                return String(decoding: older, as: UTF8.self)
            }
        }
    }

    /// The step being typed, and the text before it.
    private var typing: (step: Step, before: String, editor: ObjectIdentifier)?

    init() {
        // Two changes that reach the document together are still two steps.
        undoManager.groupsByEvent = false
    }

    /// `editor` is the one the change was typed in, if it was typed.
    func record(from old: String, to new: String, by editor: AnyObject?) {
        guard let change = Self.change(from: old, to: new) else {
            // Typing a closing bracket that is there already only moves the carets.
            if let carets, typing?.step.carets?.after == carets.before { typing?.step.carets?.after = carets.after }
            return
        }
        change.carets = carets
        let isRestoring = undoManager.isUndoing || undoManager.isRedoing
        let typist = isRestoring || undoManager.groupingLevel > 0 ? nil : editor.map(ObjectIdentifier.init)
        if let typing, typing.editor == typist, extend(typing.step, from: typing.before, with: change, to: new) { return }

        typing = typist.map { (change, old, $0) }
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { history in
            history.typing = nil
            history.carets = change.carets.map { .init(before: $0.after, after: $0.before) }
            history.restore? { change.undone(in: $0) }
            history.carets = nil
        }
        undoManager.endUndoGrouping()
    }

    /// Letters typed one after another are one step, and so are letters deleted
    /// one after another: together they are still one insertion or one deletion,
    /// as long as both. At several carets, they are as long as no caret was moved
    /// in between. A new line starts a new step.
    private func extend(_ step: Step, from before: String, with change: Step, to new: String) -> Bool {
        var isTyped = change.old.isEmpty && !step.new.isEmpty && !change.new.contains(0x0A)
        var isDeleted = change.new.isEmpty && step.new.isEmpty
        if let last = step.carets, let next = change.carets, last.after == next.before {
            isTyped = next.isTyped && !last.isDeleted
            isDeleted = next.isDeleted && last.isDeleted
        } else if step.carets != nil || change.carets != nil { return false }
        guard isTyped || isDeleted, let both = Self.change(from: before, to: new),
              change.carets != nil || both.old.count == step.old.count + change.old.count
                && both.new.count == step.new.count + change.new.count else { return false }
        (step.start, step.old, step.new) = (both.start, both.old, both.new)
        if let after = change.carets?.after { step.carets?.after = after }
        return true
    }

    /// The one stretch in which two texts differ. It never parts a character.
    private static func change(from old: String, to new: String) -> Step? {
        var old = old, new = new
        return old.withUTF8 { old in new.withUTF8 { new in change(from: old, to: new) } }
    }

    private static func change(from old: UnsafeBufferPointer<UInt8>, to new: UnsafeBufferPointer<UInt8>) -> Step? {
        let shorter = min(old.count, new.count)
        // Blocks first: this runs on every key, over the whole text.
        var head = 0
        for block in [4096, 64, 1] {
            while head + block <= shorter, isSame(old, head, new, head, block) { head += block }
        }
        guard head < max(old.count, new.count) else { return nil }
        var tail = 0
        for block in [4096, 64, 1] {
            while tail + block <= shorter - head,
                  isSame(old, old.count - tail - block, new, new.count - tail - block, block) { tail += block }
        }
        func isInside(_ text: UnsafeBufferPointer<UInt8>, _ index: Int) -> Bool {
            index < text.count && text[index] & 0xC0 == 0x80
        }
        while head > 0, isInside(old, head) || isInside(new, head) { head -= 1 }
        while tail > 0, isInside(old, old.count - tail) || isInside(new, new.count - tail) { tail -= 1 }
        return Step(start: head, old: Array(old[head..<(old.count - tail)]), new: Array(new[head..<(new.count - tail)]))
    }

    private static func isSame(
        _ one: UnsafeBufferPointer<UInt8>, _ start: Int,
        _ other: UnsafeBufferPointer<UInt8>, _ otherStart: Int, _ count: Int
    ) -> Bool {
        guard count > 0, let one = one.baseAddress, let other = other.baseAddress else { return count == 0 }
        return memcmp(one + start, other + otherStart, count) == 0
    }
}
