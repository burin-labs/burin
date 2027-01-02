//
//  NativeCodeEditorView+TextCoordinator+Editing.swift
//  burin
//
//  Text-mutation commands invoked by keybindings or NSTextView delegate
//  callbacks: multi-selection insert / paste / delete, caret expansion,
//  occurrence selection, indent / outdent, line manipulation (move, copy,
//  delete, insert above/below, join, comment toggle).
//

import AppKit
import LSPClient
import SwiftUI

extension NativeCodeEditorView.Coordinator {
    @discardableResult
    func insertText(_ insertString: Any, replacementRange: NSRange, in textView: NSTextView) -> Bool {
        guard replacementRange.location == NSNotFound,
              textView.burinSelectedRanges.count > 1,
              let string = insertedString(from: insertString),
              !string.isEmpty,
              !textView.hasMarkedText()
        else { return false }
        return replaceSelections(in: textView, replacements: [string])
    }

    func insertNewline(in textView: NSTextView) -> Bool {
        guard !textView.hasMarkedText(), let text = textView.textStorage?.mutableString else { return false }
        let lines = textView.burinSelectedRanges.map { newLine(at: $0, in: text) }
        return replaceSelections(in: textView, replacements: lines.map { $0.before + $0.after }, caretsBeforeEnd: lines.map(\.after.utf16.count))
    }

    /// A new line starts where its line does, or a step further after an opening
    /// bracket. `after` puts the closing one on a line of its own.
    private func newLine(at selection: NSRange, in text: NSString) -> (before: String, after: String) {
        let start = text.lineRange(for: NSRange(location: selection.location, length: 0)).location
        let line = text.substring(with: NSRange(location: start, length: selection.location - start))
        let same = "\n" + line.prefix { $0 == " " || $0 == "\t" }
        let language = filePath.map(ProjectStateManager.shared.effectiveLanguageId(forPath:)) ?? "plaintext"
        guard !["plaintext", "markdown"].contains(language), let last = line.last(where: { !$0.isWhitespace }) else { return (same, "") }
        if last == ":", language == "python" { return (same + effectiveIndent, "") }
        guard let close = ["(": ")", "[": "]", "{": "}"][last] else { return (same, "") }
        let end = NSMaxRange(selection)
        let isBetween = end < text.length && text.substring(with: NSRange(location: end, length: 1)) == close
        return (same + effectiveIndent, isBetween ? same : "")
    }

    @discardableResult
    func pasteAtSelections(in textView: NSTextView, from pasteboard: NSPasteboard = .general) -> Bool {
        let selections = textView.burinSelectedRanges
        guard selections.count > 1,
              let paste = pasteboard.string(forType: .string)
        else { return false }
        let replacements = replacementsForPaste(paste, selectionCount: selections.count)
        return replaceSelections(in: textView, replacements: replacements)
    }

    @discardableResult
    func deleteSelections(direction: NativeEditorDeleteDirection, in textView: NSTextView) -> Bool {
        let selections = textView.burinSelectedRanges
        guard selections.count > 1 || selections.contains(where: { $0.length > 0 }) else { return false }
        let ranges = NativeEditorSelectionEngine.deletionRanges(
            in: textView.string,
            selections: selections,
            direction: direction
        )
        guard !ranges.isEmpty else { return true }
        return replaceSelections(in: textView, selections: ranges, replacements: [""])
    }

    private func insertedString(from insertString: Any) -> String? {
        if let string = insertString as? String { return string }
        if let attributed = insertString as? NSAttributedString { return attributed.string }
        return nil
    }

    private func replacementsForPaste(_ paste: String, selectionCount: Int) -> [String] {
        var lines = paste.components(separatedBy: "\n")
        if lines.last == "", lines.count == selectionCount + 1 {
            lines.removeLast()
        }
        return lines.count == selectionCount ? lines : [paste]
    }

    /// Only where the code still is what the edit was made from. The person, or
    /// another editor of the same document, may have changed it since.
    func apply(_ acceptance: InlineEditService.Acceptance) {
        let result = acceptance.result, range = result.selectionRange
        guard let textView, result.filePath == filePath else { return }
        acceptance.reachedEditor = true
        let place = document.map { ObjectIdentifier($0) } ?? ObjectIdentifier(self)
        let text = textView.string as NSString
        guard !acceptance.documents.contains(place),
              range.location <= text.length, range.length <= text.length - range.location,
              text.substring(with: range).isSameText(as: result.originalCode),
              textView.shouldChangeText(in: range, replacementString: result.editedCode) else { return }
        // Before the change: the document's other editors see it at once.
        acceptance.documents.insert(place)
        textView.replaceCharacters(in: range, with: result.editedCode)
        textView.didChangeText()
    }

    @discardableResult
    private func replaceSelections(
        in textView: NSTextView,
        selections: [NSRange]? = nil,
        replacements: [String],
        caretsBeforeEnd: [Int] = []
    ) -> Bool {
        let selectionRanges = selections ?? textView.burinSelectedRanges
        guard let plan = NativeEditorSelectionEngine.replacementPlan(
            textLength: textView.textStorage?.length ?? 0,
            selections: selectionRanges,
            replacements: replacements,
            caretsBeforeEnd: caretsBeforeEnd
        ) else { return false }

        textView.undoManager?.beginUndoGrouping()
        defer { textView.undoManager?.endUndoGrouping() }

        for operation in plan.operations.sorted(by: { $0.range.location > $1.range.location }) {
            guard textView.shouldChangeText(in: operation.range, replacementString: operation.string) else {
                return false
            }
            textView.replaceCharacters(in: operation.range, with: operation.string)
        }
        textView.setBurinSelectedRanges(plan.resultingSelections)
        textView.didChangeText()
        return true
    }

    @discardableResult
    func collapseExtraSelections(in textView: NSTextView) -> Bool {
        let selections = textView.burinSelectedRanges
        guard selections.count > 1, let primary = selections.first else { return false }
        textView.setSelectedRange(primary)
        updateEditorStateProvider(from: textView, selections: [primary])
        return true
    }

    func addCaretVertically(_ direction: NativeEditorVerticalDirection, in textView: NSTextView) {
        let ranges = NativeEditorSelectionEngine.addCaretVertically(
            direction: direction,
            in: textView.string,
            selections: textView.burinSelectedRanges
        )
        textView.setBurinSelectedRanges(ranges)
    }

    func expandSelectionsToLines(in textView: NSTextView) {
        let ranges = NativeEditorSelectionEngine.expandSelectionsToLines(
            in: textView.string,
            selections: textView.burinSelectedRanges
        )
        textView.setBurinSelectedRanges(ranges)
    }

    func addNextOccurrence(in textView: NSTextView) {
        let ranges = NativeEditorSelectionEngine.addNextOccurrence(
            in: textView.string,
            selections: textView.burinSelectedRanges
        )
        textView.setBurinSelectedRanges(ranges)
        if let last = ranges.last {
            textView.scrollRangeToVisible(last)
        }
    }

    func skipNextOccurrence(in textView: NSTextView) {
        let ranges = NativeEditorSelectionEngine.skipNextOccurrence(
            in: textView.string,
            selections: textView.burinSelectedRanges
        )
        textView.setBurinSelectedRanges(ranges)
        if let last = ranges.last {
            textView.scrollRangeToVisible(last)
        }
    }

    func selectAllOccurrences(in textView: NSTextView) {
        let ranges = NativeEditorSelectionEngine.allOccurrences(
            in: textView.string,
            selections: textView.burinSelectedRanges
        )
        textView.setBurinSelectedRanges(ranges)
        if let first = ranges.first {
            textView.scrollRangeToVisible(first)
        }
    }

    func extendColumnSelection(_ direction: NativeEditorVerticalDirection, in textView: NSTextView) {
        let ranges = NativeEditorSelectionEngine.extendColumnSelection(
            direction: direction,
            in: textView.string,
            selections: textView.burinSelectedRanges
        )
        textView.setBurinSelectedRanges(ranges)
    }

    func indentSelection(in textView: NSTextView) {
        let range = textView.selectedRange
        let text = textView.string as NSString
        let lineRange = text.lineRange(for: range)
        let selectedText = text.substring(with: lineRange)
        let indented = selectedText.components(separatedBy: "\n")
            .map { line in line.isEmpty ? line : effectiveIndent + line }
            .joined(separator: "\n")

        if textView.shouldChangeText(in: lineRange, replacementString: indented) {
            textView.replaceCharacters(in: lineRange, with: indented)
            textView.didChangeText()
            let newLineRange = (textView.string as NSString).lineRange(for: NSRange(location: lineRange.location, length: 0))
            let newEnd = lineRange.location + (indented as NSString).length
            textView.setSelectedRange(NSRange(location: newLineRange.location, length: newEnd - newLineRange.location))
        }
    }

    func outdentSelection(in textView: NSTextView) {
        let range = textView.selectedRange
        let text = textView.string as NSString
        let lineRange = text.lineRange(for: range)
        let selectedText = text.substring(with: lineRange)
        let outdented = selectedText.components(separatedBy: "\n")
            .map { line -> String in
                if line.hasPrefix(effectiveIndent) {
                    return String(line.dropFirst(effectiveIndent.count))
                } else if line.hasPrefix("\t") {
                    return String(line.dropFirst(1))
                }
                return line
            }
            .joined(separator: "\n")

        if textView.shouldChangeText(in: lineRange, replacementString: outdented) {
            textView.replaceCharacters(in: lineRange, with: outdented)
            textView.didChangeText()
        }
    }

    func moveLines(direction: EditorMoveDirection, in textView: NSTextView) {
        let nsText = textView.string as NSString
        let lineRange = nsText.lineRange(for: textView.selectedRange)
        let lineText = nsText.substring(with: lineRange)

        switch direction {
        case .up:
            guard lineRange.location > 0 else { return }
            let prevLineRange = nsText.lineRange(for: NSRange(location: lineRange.location - 1, length: 0))
            let prevText = nsText.substring(with: prevLineRange)
            let movedBlock = lineText.hasSuffix("\n") ? String(lineText.dropLast()) : lineText
            let prevBlock = prevText.hasSuffix("\n") ? String(prevText.dropLast()) : prevText
            let replacement = movedBlock + "\n" + prevBlock + (lineRange.location + lineRange.length >= nsText.length ? "" : "\n")
            let combinedRange = NSRange(location: prevLineRange.location, length: lineRange.location + lineRange.length - prevLineRange.location)
            let trimmedReplacement = replacement.hasSuffix("\n") && combinedRange.location + combinedRange.length >= nsText.length
                ? String(replacement.dropLast()) : replacement

            if textView.shouldChangeText(in: combinedRange, replacementString: trimmedReplacement) {
                let cursorOffset = textView.selectedRange.location - lineRange.location
                let selLength = textView.selectedRange.length
                textView.replaceCharacters(in: combinedRange, with: trimmedReplacement)
                textView.setSelectedRange(NSRange(location: prevLineRange.location + cursorOffset, length: selLength))
                textView.didChangeText()
            }
        case .down:
            let endOfLine = lineRange.location + lineRange.length
            guard endOfLine < nsText.length else { return }
            let nextLineRange = nsText.lineRange(for: NSRange(location: endOfLine, length: 0))
            let nextText = nsText.substring(with: nextLineRange)
            let movedBlock = lineText.hasSuffix("\n") ? String(lineText.dropLast()) : lineText
            let nextBlock = nextText.hasSuffix("\n") ? String(nextText.dropLast()) : nextText
            let replacement = nextBlock + "\n" + movedBlock + (nextLineRange.location + nextLineRange.length >= nsText.length ? "" : "\n")
            let combinedRange = NSRange(location: lineRange.location, length: nextLineRange.location + nextLineRange.length - lineRange.location)
            let trimmedReplacement = replacement.hasSuffix("\n") && combinedRange.location + combinedRange.length >= nsText.length
                ? String(replacement.dropLast()) : replacement

            if textView.shouldChangeText(in: combinedRange, replacementString: trimmedReplacement) {
                let cursorOffset = textView.selectedRange.location - lineRange.location
                let selLength = textView.selectedRange.length
                let newBase = lineRange.location + (nextBlock as NSString).length + 1
                textView.replaceCharacters(in: combinedRange, with: trimmedReplacement)
                textView.setSelectedRange(NSRange(location: newBase + cursorOffset, length: selLength))
                textView.didChangeText()
            }
        }
    }

    func deleteLine(in textView: NSTextView) {
        let nsText = textView.string as NSString
        let lineRange = nsText.lineRange(for: textView.selectedRange)
        if textView.shouldChangeText(in: lineRange, replacementString: "") {
            let newCursorPos = lineRange.location
            textView.replaceCharacters(in: lineRange, with: "")
            textView.setSelectedRange(NSRange(location: min(newCursorPos, (textView.string as NSString).length), length: 0))
            textView.didChangeText()
        }
    }

    func duplicateLine(in textView: NSTextView) {
        let nsText = textView.string as NSString
        let lineRange = nsText.lineRange(for: textView.selectedRange)
        let lineText = nsText.substring(with: lineRange)
        let insertionPoint = lineRange.location + lineRange.length
        let textToInsert = lineText.hasSuffix("\n") ? lineText : "\n" + lineText
        let insertRange = NSRange(location: insertionPoint, length: 0)

        if textView.shouldChangeText(in: insertRange, replacementString: textToInsert) {
            textView.replaceCharacters(in: insertRange, with: textToInsert)
            let cursorOffset = textView.selectedRange.location - lineRange.location
            textView.setSelectedRange(NSRange(location: insertionPoint + cursorOffset, length: textView.selectedRange.length))
            textView.didChangeText()
        }
    }

    func insertLineAbove(in textView: NSTextView) {
        let nsText = textView.string as NSString
        let lineRange = nsText.lineRange(for: textView.selectedRange)
        let currentLine = nsText.substring(with: lineRange)
        let indent = String(currentLine.prefix(while: { $0 == " " || $0 == "\t" }))
        let insertion = indent + "\n"
        let insertRange = NSRange(location: lineRange.location, length: 0)
        if textView.shouldChangeText(in: insertRange, replacementString: insertion) {
            textView.replaceCharacters(in: insertRange, with: insertion)
            textView.setSelectedRange(NSRange(location: lineRange.location + indent.count, length: 0))
            textView.didChangeText()
        }
    }

    func insertLineBelow(in textView: NSTextView) {
        let nsText = textView.string as NSString
        let lineRange = nsText.lineRange(for: textView.selectedRange)
        let currentLine = nsText.substring(with: lineRange)
        let indent = String(currentLine.prefix(while: { $0 == " " || $0 == "\t" }))
        let endOfLine = lineRange.location + lineRange.length
        let insertion: String
        let cursorPos: Int

        if endOfLine > 0 && nsText.substring(with: NSRange(location: endOfLine - 1, length: 1)) == "\n" {
            insertion = indent + "\n"
            cursorPos = endOfLine + indent.count
        } else {
            insertion = "\n" + indent
            cursorPos = endOfLine + 1 + indent.count
        }

        let insertRange = NSRange(location: endOfLine, length: 0)
        if textView.shouldChangeText(in: insertRange, replacementString: insertion) {
            textView.replaceCharacters(in: insertRange, with: insertion)
            textView.setSelectedRange(NSRange(location: cursorPos, length: 0))
            textView.didChangeText()
        }
    }

    func deleteToBeginningOfLine(in textView: NSTextView) {
        let nsText = textView.string as NSString
        let lineRange = nsText.lineRange(for: textView.selectedRange)
        let lineStart = lineRange.location
        let cursorPos = textView.selectedRange.location
        guard cursorPos > lineStart else { return }
        let deleteRange = NSRange(location: lineStart, length: cursorPos - lineStart)
        if textView.shouldChangeText(in: deleteRange, replacementString: "") {
            textView.replaceCharacters(in: deleteRange, with: "")
            textView.didChangeText()
        }
    }

    func deleteToEndOfLine(in textView: NSTextView) {
        let nsText = textView.string as NSString
        let lineRange = nsText.lineRange(for: textView.selectedRange)
        let lineEnd = lineRange.location + lineRange.length
        let cursorPos = textView.selectedRange.location
        let actualEnd = lineEnd > 0 && nsText.substring(with: NSRange(location: lineEnd - 1, length: 1)) == "\n"
            ? lineEnd - 1 : lineEnd
        guard cursorPos < actualEnd else { return }
        let deleteRange = NSRange(location: cursorPos, length: actualEnd - cursorPos)
        if textView.shouldChangeText(in: deleteRange, replacementString: "") {
            textView.replaceCharacters(in: deleteRange, with: "")
            textView.didChangeText()
        }
    }

    func joinLines(in textView: NSTextView) {
        let nsText = textView.string as NSString
        let lineRange = nsText.lineRange(for: textView.selectedRange)
        let lineEnd = lineRange.location + lineRange.length
        guard lineEnd < nsText.length else { return }
        let nextLineRange = nsText.lineRange(for: NSRange(location: lineEnd, length: 0))
        let nextLine = nsText.substring(with: nextLineRange)
        let trimmedNext = nextLine.trimmingCharacters(in: .whitespaces)
        let currentLineEnd = lineEnd - 1
        guard currentLineEnd >= lineRange.location else { return }
        let joinRange = NSRange(location: currentLineEnd, length: nextLineRange.location + nextLineRange.length - currentLineEnd)
        let replacement = " " + (trimmedNext.hasSuffix("\n") ? String(trimmedNext.dropLast()) : trimmedNext)

        if textView.shouldChangeText(in: joinRange, replacementString: replacement) {
            textView.replaceCharacters(in: joinRange, with: replacement)
            textView.setSelectedRange(NSRange(location: currentLineEnd + 1, length: 0))
            textView.didChangeText()
        }
    }

    func toggleLineComment(in textView: NSTextView) {
        let nsText = textView.string as NSString
        let lineRange = nsText.lineRange(for: textView.selectedRange)
        let selectedText = nsText.substring(with: lineRange)
        let lines = selectedText.components(separatedBy: "\n")
        let (commentPrefix, commentSuffix) = commentDelimitersForLanguage()
        let nonEmptyLines = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let allCommented = nonEmptyLines.allSatisfy { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix(commentPrefix)
        }

        let toggled: String
        if allCommented {
            toggled = lines.map { line -> String in
                guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
                let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                var rest = String(line.dropFirst(indent.count))
                if let suffix = commentSuffix {
                    if rest.hasSuffix(" " + suffix) {
                        rest = String(rest.dropLast(suffix.count + 1))
                    } else if rest.hasSuffix(suffix) {
                        rest = String(rest.dropLast(suffix.count))
                    }
                }
                if rest.hasPrefix(commentPrefix + " ") {
                    return indent + String(rest.dropFirst(commentPrefix.count + 1))
                } else if rest.hasPrefix(commentPrefix) {
                    return indent + String(rest.dropFirst(commentPrefix.count))
                }
                return line
            }.joined(separator: "\n")
        } else {
            let minIndent = nonEmptyLines.map { line in
                line.prefix(while: { $0 == " " || $0 == "\t" }).count
            }.min() ?? 0

            toggled = lines.map { line -> String in
                guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
                let indent = String(repeating: " ", count: minIndent)
                let rest = String(line.dropFirst(minIndent))
                return indent + commentPrefix + " " + rest + (commentSuffix.map { " " + $0 } ?? "")
            }.joined(separator: "\n")
        }

        if textView.shouldChangeText(in: lineRange, replacementString: toggled) {
            textView.replaceCharacters(in: lineRange, with: toggled)
            textView.setSelectedRange(NSRange(location: lineRange.location, length: (toggled as NSString).length))
            textView.didChangeText()
        }
    }

    func commentDelimitersForLanguage() -> (prefix: String, suffix: String?) {
        guard let path = filePath else { return ("//", nil) }
        let languageId = ProjectStateManager.shared.effectiveLanguageId(forPath: path)
        return LanguageRegistry.shared.lineCommentDelimiters(forExtension: languageId)
    }
}
