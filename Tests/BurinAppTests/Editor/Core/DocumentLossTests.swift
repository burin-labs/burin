import AcceptanceSupport
import AppKit
import SwiftUI
import BurinCore
import XCTest
@testable import BurinApp

/// Text that reached the document or its file must not be written over by
/// someone who had not seen it.
@MainActor
final class DocumentLossTests: XCTestCase {
    private var url: URL!
    private var document: DocumentModel!

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("document-loss-\(UUID().uuidString).swift")
        try "one\ntwo\nthree\n".write(to: url, atomically: true, encoding: .utf8)
        document = DocumentModel(filePath: url.path)
    }

    override func tearDown() async throws {
        document.stopWatching()
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Editors

    func testEveryEditorHasAChangeAtOnceAndUndoTakesItBackAlone() {
        let editors = [Editor(document), Editor(document)]
        editors[0].view.setSelectedRange(NSRange(location: 8, length: 0))
        write("agent\n" + document.content)
        XCTAssertEqual(editors.map(\.view.string), [document.content, document.content])
        XCTAssertEqual(editors[0].view.selectedRange().location, 14, "the caret stays with its text")
        settle()
        editors[0].type(" typed", at: 13)
        XCTAssertEqual(document.content, "agent\none\ntwo\nthree typed\n".replacingOccurrences(of: "two\nthree typed", with: "two typed\nthree"))
        settle()

        editors[0].undo.undo()
        settle()
        XCTAssertEqual(document.content, "agent\none\ntwo\nthree\n")
        XCTAssertEqual(editors[1].view.string, document.content)
        editors[0].undo.undo()
        settle()
        XCTAssertEqual(document.content, "one\ntwo\nthree\n", "only now, as a step of its own")
        editors[0].undo.redo()
        editors[0].undo.redo()
        settle()
        XCTAssertEqual(document.content, "agent\none\ntwo typed\nthree\n")
    }

    /// Two panes share their window's undo manager; two windows each have one.
    /// The document has one history either way: every step goes to the text
    /// before it, in whichever pane or window the person asks.
    func testUndoAlwaysGoesToAnOlderText() {
        for sharesWindow in [true, false] {
            for typesInTurn in [false, true] {
                write("one\ntwo\nthree\n")
                document.undoManager.removeAllActions()
                let window = UndoHost(frame: .zero)
                let editors = [Editor(document, in: window), Editor(document, in: sharesWindow ? window : UndoHost(frame: .zero))]
                editors[0].view.setSelectedRange(NSRange(location: 3, length: 0))
                editors[1].view.setSelectedRange(NSRange(location: 13, length: 0))
                var texts = [document.content]
                for (index, letter) in "abcdef".enumerated() {
                    editors[typesInTurn ? index % 2 : 0].view.insertText(String(letter), replacementRange: .none)
                    settle()
                    texts.append(document.content)
                }
                let what = "sharesWindow \(sharesWindow), typesInTurn \(typesInTurn)"
                XCTAssertEqual(texts.last, typesInTurn ? "oneace\ntwo\nthreebdf\n" : "oneabcdef\ntwo\nthree\n", what)

                var place = texts.count - 1
                for step in 0..<20 where editors[step % 2].undo.canUndo {
                    editors[step % 2].undo.undo()
                    settle()
                    let older = texts.firstIndex(of: document.content) ?? .max
                    XCTAssertLessThan(older, place, "\(what): \(document.content.debugDescription)")
                    place = older
                    XCTAssertEqual(editors.map(\.view.string), [document.content, document.content], what)
                }
                XCTAssertEqual(document.content, texts.first, what)
                for step in 0..<20 where editors[step % 2].undo.canRedo {
                    editors[step % 2].undo.redo()
                    settle()
                }
                XCTAssertEqual(document.content, texts.last, "\(what): redo")
                XCTAssertEqual(editors.map(\.view.string), [document.content, document.content], what)
            }
        }
    }

    /// Command-Z through a real window. The caret goes to what was undone, and
    /// another window on the same file keeps its caret.
    func testCommandZReachesTheDocumentsHistory() {
        let editors = [Editor(document), Editor(document)]
        let windows = editors.map { editor in
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = editor.view
            window.makeFirstResponder(editor.view)
            return window
        }
        defer { windows.forEach { $0.close() } }
        for letter in "abc" { editors[0].type(String(letter), at: editors[0].view.string.utf16.count) }
        settle()
        editors[0].view.setSelectedRange(NSRange(location: 4, length: 0))
        editors[1].view.setSelectedRange(NSRange(location: 2, length: 0))
        let undo = #selector(NativeEditorTextView.undo(_:)), redo = #selector(NativeEditorTextView.redo(_:))
        XCTAssertEqual([undo, redo].map(NSStringFromSelector), ["undo:", "redo:"], "what the Edit menu sends")
        XCTAssertTrue(editors[1].view.validateMenuItem(NSMenuItem(title: "", action: undo, keyEquivalent: "")))
        XCTAssertFalse(editors[1].view.validateMenuItem(NSMenuItem(title: "", action: redo, keyEquivalent: "")))

        XCTAssertTrue(windows[1].firstResponder?.tryToPerform(undo, with: nil) == true)
        XCTAssertEqual(document.content, "one\ntwo\nthree\n", "the letters are one step")
        XCTAssertEqual(editors[1].view.selectedRange().location, 14)
        XCTAssertEqual(editors[0].view.selectedRange().location, 4)
        XCTAssertFalse(document.undoManager.canUndo)
        XCTAssertTrue(windows[1].firstResponder?.tryToPerform(redo, with: nil) == true)
        XCTAssertEqual(document.content, "one\ntwo\nthree\nabc")
        XCTAssertEqual(editors.map(\.view.string), [document.content, document.content])
    }

    func testARunOfLettersIsOneStepEvenAmongEqualOnes() {
        write("aaa)))")
        document.undoManager.removeAllActions()
        let editor = Editor(document)
        editor.view.setSelectedRange(NSRange(location: 1, length: 0))
        for letter in "aaba" { editor.view.insertText(String(letter), replacementRange: .none) }
        XCTAssertEqual(document.content, "aaabaaa)))")
        for _ in 0..<3 { editor.view.deleteBackward(nil) }
        XCTAssertEqual(document.content, "aaaa)))")
        for _ in 0..<2 { editor.view.deleteForward(nil) }
        XCTAssertEqual(document.content, "aa)))")
        editor.undo.undo()
        XCTAssertEqual(document.content, "aaabaaa)))", "deleting is a step")
        editor.undo.undo()
        XCTAssertEqual(document.content, "aaa)))", "and typing another")
        XCTAssertFalse(editor.undo.canUndo)
        editor.undo.redo()
        editor.undo.redo()
        XCTAssertEqual(document.content, "aa)))")
    }

    /// The input method owns what it is composing until it is committed.
    func testComposedTextIsLeftAloneAndThenMerged() {
        for ending in ["commit", "give up", "cancel"] {
            write("one\ntwo\nthree\n")
            let editor = Editor(document)
            editor.view.setSelectedRange(NSRange(location: 7, length: 0))
            editor.view.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: .none)
            write("agent\n" + document.content)
            settle()
            XCTAssertTrue(editor.view.hasMarkedText())
            XCTAssertEqual(editor.view.string, "one\ntwoにほ\nthree\n")
            let composed: String
            switch ending {
            case "commit":
                editor.view.insertText("日本", replacementRange: .none)
                composed = "日本"
            case "give up":
                editor.view.unmarkText()
                composed = "にほ"
            default:
                editor.view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: .none)
                composed = ""
            }
            settle()
            XCTAssertEqual(document.content, "agent\none\ntwo\(composed)\nthree\n", ending)
            XCTAssertEqual(editor.view.string, document.content, ending)
            guard ending == "commit" else { continue }
            editor.undo.undo()
            settle()
            XCTAssertEqual(document.content, "agent\none\ntwo\nthree\n", "what was composed is the last step")
            XCTAssertEqual(editor.view.string, document.content)
        }
    }

    // MARK: - The file

    func testFormattingOnSaveKeepsWhatWasTypedMeanwhile() async throws {
        let script = url.deletingPathExtension().appendingPathExtension("sh")
        try "#!/bin/sh\nsleep 1\nsed 's/^two$/  two/' \"$1\" > \"$1.new\" && mv \"$1.new\" \"$1\"\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let formatter = FormatterService.shared
        let before = (formatter.formatOnSave, formatter.formatterConfigs)
        defer {
            (formatter.formatOnSave, formatter.formatterConfigs) = before
            try? FileManager.default.removeItem(at: script)
        }
        formatter.formatOnSave = true
        formatter.formatterConfigs["swift"] = FormatterConfig(command: script.path)

        let text = document.content
        write(text + "four\n")
        let editor = Editor(document)
        let saving = Task { await EditorView().saveWithFormatting(doc: document, path: url.path) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text + "four\n", "the formatter is at work")
        editor.type(" typed", at: 18)
        await saving.value
        XCTAssertEqual(document.content, "one\n  two\nthree\nfour typed\n")
        XCTAssertEqual(editor.view.string, document.content)
        XCTAssertEqual(editor.view.selectedRange().location, 26, "the caret stays after what was typed")
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertNil(document.conflict)
    }

    /// The formatter would be the project's own program.
    func testFormattingOnSaveInAnUntrustedFolderOnlySaves() async throws {
        let root = url.deletingPathExtension()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("format.sh"), file = root.appendingPathComponent("file.swift")
        try "#!/bin/sh\nsed 's/^two$/  two/' \"$1\" > \"$1.new\" && mv \"$1.new\" \"$1\"\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try "one\n".write(to: file, atomically: true, encoding: .utf8)
        document.stopWatching()
        document = DocumentModel(filePath: file.path)

        let formatter = FormatterService.shared, selection = WorkspaceSelection.shared
        let before = (formatter.formatOnSave, formatter.formatterConfigs, formatter.trimTrailingWhitespace)
        let workspace = selection.projectRoot.map { Workspace(primaryPath: $0) }
        defer {
            (formatter.formatOnSave, formatter.formatterConfigs, formatter.trimTrailingWhitespace) = before
            selection.configure(workspace: workspace)
            WorkspaceTrustStore.shared.forget(projectRoot: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        formatter.formatOnSave = true
        formatter.trimTrailingWhitespace = false
        formatter.formatterConfigs["swift"] = FormatterConfig(command: script.path)
        selection.configure(workspace: Workspace(primaryPath: root.path))

        write("one\ntwo\n")
        let notes = NotificationManager.shared.notifications.count
        await EditorView().saveWithFormatting(doc: document, path: file.path)
        XCTAssertEqual(document.content, "one\ntwo\n")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "one\ntwo\n")
        XCTAssertFalse(document.hasUnsavedChanges)
        XCTAssertNil(document.lastError)
        XCTAssertEqual(NotificationManager.shared.notifications.count, notes)
        document.undoManager.undo()
        XCTAssertEqual(document.content, "one\n", "the only step is what was typed")
        XCTAssertFalse(document.undoManager.canUndo)
        document.undoManager.redo()

        // The same formatter does run once the folder is trusted.
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)
        await EditorView().saveWithFormatting(doc: document, path: file.path)
        XCTAssertEqual(document.content, "one\n  two\n")
    }

    func testTypedTextWinsWhereTheFormatterChangedTheSamePlace() async throws {
        await document.format { [document] in
            document!.change(to: "one\ntwo typed\nthree\n", basedOn: document!.content)
            return "  one\n\ttwo;\n  three\n"
        }
        XCTAssertEqual(document.content, "  one\ntwo typed\n  three\n")
        write("one\n")
        let saved = await document.save()
        XCTAssertTrue(saved)
        await document.format { "ONE\n" }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "ONE\n", "a formatter that only prints")
        XCTAssertFalse(document.hasUnsavedChanges)
    }

    func testAChangeOnDiskRightAfterASaveIsTakenIn() async throws {
        for round in 0..<3 {
            write(document.content + "saved\n")
            let saved = await document.save()
            XCTAssertTrue(saved)
            // Both ways of writing: a new file in the old one's place, and in place.
            try ("agent \(round)\n" + document.content).write(to: url, atomically: round != 1, encoding: .utf8)
            for _ in 0..<100 where !document.content.contains("agent \(round)") { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertTrue(document.content.contains("agent \(round)"), "round \(round)")
            XCTAssertFalse(document.hasUnsavedChanges)
        }
    }

    func testChangesOnDiskKeepArrivingLongAfterASave() async throws {
        write(document.content + "saved\n")
        let saved = await document.save()
        XCTAssertTrue(saved)
        try await Task.sleep(for: .seconds(2))
        for (round, replacesFile) in [false, true, true, false].enumerated() {
            try "agent \(round)\n".write(to: url, atomically: replacesFile, encoding: .utf8)
            await arrival(of: "agent \(round)\n")
        }
    }

    /// Switching to another branch and back.
    func testAFileThatWasDeletedIsPickedUpWhenItReturns() async throws {
        let folder = url.deletingPathExtension()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("inner/file.txt")
        for deleted in [file, folder] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "first\n".write(to: file, atomically: true, encoding: .utf8)
            document.stopWatching()
            document = DocumentModel(filePath: file.path)
            try FileManager.default.removeItem(at: deleted)
            for _ in 0..<200 where !document.isDeletedOnDisk { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertTrue(document.isDeletedOnDisk)
            XCTAssertEqual(document.content, "first\n", "the text is kept")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "back\n".write(to: file, atomically: false, encoding: .utf8)
            await arrival(of: "back\n")
            XCTAssertFalse(document.isDeletedOnDisk)
            try "again\n".write(to: file, atomically: true, encoding: .utf8)
            await arrival(of: "again\n")
        }
    }

    /// While a file is gone its folder is watched, and others may write there
    /// all the time.
    func testAFileThatReturnsToABusyFolderIsPickedUp() async throws {
        let folder = url.deletingPathExtension()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("file.txt")
        try "first\n".write(to: file, atomically: true, encoding: .utf8)
        document.stopWatching()
        document = DocumentModel(filePath: file.path)
        let others = Task.detached {
            var count = 0
            while !Task.isCancelled {
                count += 1
                try? "x".write(to: folder.appendingPathComponent("other-\(count % 5)"), atomically: true, encoding: .utf8)
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        try FileManager.default.removeItem(at: file)
        for _ in 0..<200 where !document.isDeletedOnDisk { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(document.isDeletedOnDisk)
        try "back\n".write(to: file, atomically: true, encoding: .utf8)
        await arrival(of: "back\n")
        others.cancel()
        await others.value
    }

    /// A program that writes for longer than the editor waits is read halfway,
    /// and must be read again until it is done.
    func testAHalfWrittenFileIsNotFinal() async throws {
        let start = "one\ntwo\nthree\n"
        for typed in ["", " typed"] {
            try start.write(to: url, atomically: true, encoding: .utf8)
            document.stopWatching()
            document = DocumentModel(filePath: url.path)
            write(start.replacingOccurrences(of: "one", with: "one" + typed))
            var texts: [String] = []
            let watching = document.didChange.sink { [document] in texts.append(document!.content) }
            defer { watching.cancel() }

            let added = (0..<40).map { "line \($0)\n" }
            let writer = Task.detached { [url] in
                let file = try FileHandle(forWritingTo: url!)
                try file.truncate(atOffset: 0)
                for piece in [start] + added {
                    try file.write(contentsOf: Data(piece.utf8))
                    try await Task.sleep(for: .milliseconds(50))
                }
                try file.close()
            }
            try await writer.value
            let whole = start.replacingOccurrences(of: "one", with: "one" + typed) + added.joined()
            for _ in 0..<200 where document.content != whole || document.conflict != nil { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertEqual(document.content, whole)
            XCTAssertNil(document.conflict)
            XCTAssertEqual(document.hasUnsavedChanges, !typed.isEmpty)
            XCTAssertTrue(texts.contains { $0.contains("line 0") && $0 != whole }, "never read halfway, so this showed nothing")
        }
    }

    /// The last of a file can be written while the editor is taking in the rest.
    func testTheLastWriteIsSeenWhileAnEarlierOneIsTakenIn() async throws {
        var finished = false
        let watching = document.didChange.sink { [document, url] in
            guard !finished, document!.content == "first half\n" else { return }
            finished = true
            let file = try? FileHandle(forWritingTo: url!)
            _ = try? file?.seekToEnd()
            try? file?.write(contentsOf: Data("second half\n".utf8))
            try? file?.close()
        }
        defer { watching.cancel() }
        try "first half\n".write(to: url, atomically: false, encoding: .utf8)
        await arrival(of: "first half\nsecond half\n")
        XCTAssertTrue(finished)
    }

    func testSavingAllOnQuitDoesNotWriteOverAChangeOnDisk() throws {
        write("mine\ntwo\nthree\n")
        try "theirs\ntwo\nthree\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertFalse(UnsavedChangesManager.shared.saveAll([document]))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "theirs\ntwo\nthree\n")
        document.resolveConflict(.keepLocal)
        XCTAssertTrue(UnsavedChangesManager.shared.saveAll([document]))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "mine\ntwo\nthree\n")
    }

    func testASaveLooksAtTheFileFirst() async throws {
        // Other lines: merged.
        write(document.content + "typed\n")
        try "agent\none\ntwo\nthree\n".write(to: url, atomically: true, encoding: .utf8)
        let merged = await document.save()
        XCTAssertTrue(merged)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "agent\none\ntwo\nthree\ntyped\n")

        // The same line: asks, and writes nothing until answered.
        write("mine\none\ntwo\nthree\ntyped\n")
        let agents = "theirs\none\ntwo\nthree\ntyped\n"
        try agents.write(to: url, atomically: true, encoding: .utf8)
        for _ in 0..<2 {
            let saved = await document.save()
            XCTAssertFalse(saved)
            XCTAssertEqual(document.conflict?.diskContent, agents)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), agents)
        }
        document.resolveConflict(.keepLocal)
        let kept = await document.save()
        XCTAssertTrue(kept)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), document.content)
    }

    func testAConflictEndsWhenTheFileIsPutBack() throws {
        let saved = document.content
        write("mine\ntwo\nthree\n")
        try "theirs\ntwo\nthree\n".write(to: url, atomically: true, encoding: .utf8)
        document.readDiskChange()
        XCTAssertNotNil(document.conflict)
        try saved.write(to: url, atomically: true, encoding: .utf8)
        document.readDiskChange()
        XCTAssertNil(document.conflict)
        XCTAssertTrue(document.saveNow())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "mine\ntwo\nthree\n")
    }

    func testSavingReadsAgainAfterAFailedRead() throws {
        func allow(_ permissions: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
        document.stopWatching()
        write(document.content + "typed\n")
        try allow(0)
        document.readDiskChange()
        XCTAssertFalse(document.saveNow())
        try allow(0o644)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "one\ntwo\nthree\n")
        XCTAssertTrue(document.saveNow())
        let saved = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(saved, "one\ntwo\nthree\ntyped\n")

        // One that could not be read when it was opened is never emptied.
        try allow(0)
        document = DocumentModel(filePath: url.path)
        XCTAssertFalse(document.saveNow())
        try allow(0o644)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), saved)
        _ = document.saveNow()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), saved)
        XCTAssertEqual(document.content, saved)
    }

    /// Two ways to store an accent are two texts to a file.
    func testAnAccentStoredDifferentlyIsAChange() throws {
        write("caf\u{E9}\n")
        XCTAssertTrue(document.saveNow())
        write("cafe\u{301}\n")
        XCTAssertTrue(document.hasUnsavedChanges)
        try "x\n".write(to: url, atomically: true, encoding: .utf8)
        document.readDiskChange()
        document.resolveConflict(.keepLocal)
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertTrue(document.saveNow())
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).utf8.elementsEqual("cafe\u{301}\n".utf8))
        write("caf\u{E9}\n")
        try "caf\u{E9}\n".write(to: url, atomically: true, encoding: .utf8)
        document.readDiskChange()
        XCTAssertFalse(document.hasUnsavedChanges)
    }

    // MARK: - All at once

    /// Two editors, an agent, a formatter and other programs writing the file, in
    /// any order, often without having seen each other's last change, with undo
    /// and redo in between. Every insertion carries a character used once, so a
    /// loss cannot hide: only what was undone may be missing.
    func testNothingInsertedIsLostWhateverTheOrder() async throws {
        for seed in 0..<UInt64(300) {
            var random = Seeded(state: seed)
            let marks = Marks()
            let start = (0..<Int.random(in: 0...12, using: &random)).map { "line \($0 % 5) é👍\(["\n", "\r\n"].randomElement(using: &random)!)" }.joined()
            try start.write(to: url, atomically: true, encoding: .utf8)
            document.stopWatching()
            document = DocumentModel(filePath: url.path)
            document.stopWatching() // Its events would make the order differ between runs.
            let window = UndoHost(frame: .zero)
            let editors = [Editor(document, in: window), Editor(document, in: seed % 2 == 0 ? window : UndoHost(frame: .zero))]
            var agentSaw = document.content
            var log: [String] = []
            let opened = document.content
            /// Every text the document has had, each with its place in time.
            var texts = [opened]
            let watching = document.didChange.sink { [document] in texts.append(document!.content) }
            defer { watching.cancel() }

            for _ in 0..<25 {
                let editor = editors.randomElement(using: &random)!
                let step = Int.random(in: 0..<13, using: &random)
                log.append("\(step)")
                switch step {
                case 0...2:
                    if editor.view.hasMarkedText() {
                        marks.forget(editor.composed)
                        editor.view.insertText(marks.next(), replacementRange: .none)
                        break
                    }
                    let edit = marks.edit(editor.view.string, using: &random)
                    editor.view.insertText(edit.text, replacementRange: edit.range)
                case 3:
                    guard !editor.view.hasMarkedText() else { editor.view.unmarkText(); break }
                    let place = marks.place(in: editor.view.string, using: &random).location
                    editor.composed = marks.next()
                    editor.view.setMarkedText(editor.composed, selectedRange: NSRange(location: 1, length: 0),
                                              replacementRange: NSRange(location: place, length: 0))
                case 4: agentSaw = document.content
                case 5:
                    let changed = marks.apply(to: agentSaw, using: &random)
                    document.change(to: changed, basedOn: agentSaw)
                    agentSaw = changed
                case 6:
                    let onDisk = try String(contentsOf: url, encoding: .utf8)
                    try marks.apply(to: onDisk, using: &random).write(to: url, atomically: true, encoding: .utf8)
                case 7: document.readDiskChange()
                case 8:
                    guard await document.save() else { break }
                    let formatted = document.content.replacingOccurrences(of: "line", with: "  line")
                    let typed = editor.view.hasMarkedText() ? nil : marks.edit(editor.view.string, using: &random)
                    let isInPlace = Bool.random(using: &random)
                    try await document.format { [url] in
                        if let typed { editor.view.insertText(typed.text, replacementRange: typed.range) }
                        if isInPlace { try formatted.write(to: url!, atomically: true, encoding: .utf8) }
                        return formatted
                    }
                case 9, 10:
                    let isUndo = step == 9 || Bool.random(using: &random)
                    guard isUndo ? editor.undo.canUndo : editor.undo.canRedo else { break }
                    let before = document.content
                    if isUndo { editor.undo.undo() } else { editor.undo.redo() }
                    XCTAssertTrue(texts.dropLast().contains { $0.isSameText(as: document.content) }, "a text it never had, seed \(seed) \(log)")
                    marks.move(from: before, to: document.content)
                default: settle()
                }
                marks.restore(in: document.content)
                if let conflict = document.conflict {
                    // Both versions are there to choose from.
                    marks.check(in: document.content + conflict.diskContent + editors.map(\.view.string).joined(), "seed \(seed) \(log)")
                    document.resolveConflict(.keepLocal)
                    marks.forget(notIn: document.content + editors.map(\.view.string).joined())
                }
            }
            editors.forEach { $0.view.unmarkText() }
            settle()
            document.readDiskChange()
            if document.conflict != nil {
                marks.check(in: document.content + document.conflict!.diskContent, "seed \(seed) \(log)")
                document.resolveConflict(.keepLocal)
                marks.forget(notIn: document.content)
            }
            settle()
            marks.check(in: document.content, "seed \(seed) \(log)")
            for editor in editors {
                XCTAssertTrue(editor.view.string.utf16.elementsEqual(document.content.utf16), "seed \(seed) \(log)")
            }
            // From the newest text all the way back, and forward again.
            while document.undoManager.canRedo { document.undoManager.redo() }
            settle()
            let last = document.content
            while document.undoManager.canUndo { document.undoManager.undo() }
            settle()
            XCTAssertTrue(document.content.isSameText(as: opened), "undo, seed \(seed) \(log)")
            while document.undoManager.canRedo { document.undoManager.redo() }
            settle()
            XCTAssertTrue(document.content.isSameText(as: last), "redo, seed \(seed) \(log)")
            XCTAssertTrue(editors.allSatisfy { $0.view.string.isSameText(as: last) }, "seed \(seed) \(log)")
            guard testRun?.failureCount == 0 else { return }
        }
    }

    // MARK: - Support

    private func write(_ text: String) { document.change(to: text, basedOn: document.content) }

    private func arrival(of text: String, line: UInt = #line) async {
        for _ in 0..<200 where document.content != text { try? await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(document.content, text, line: line)
        XCTAssertFalse(document.hasUnsavedChanges, line: line)
    }

    /// Lets the editors take in what changed. That is queued on the main run
    /// loop, and can queue more once.
    private func settle() {
        for _ in 0..<2 {
            let ran = expectation(description: "what was queued has run")
            RunLoop.main.perform { ran.fulfill() }
            wait(for: [ran], timeout: 60)
        }
    }

    /// A text view and its coordinator, with an undo history as in a window.
    @MainActor
    private final class Editor {
        let view = NativeEditorTextView(usingTextLayoutManager: false)
        let coordinator: NativeCodeEditorView.Coordinator
        var composed = ""
        private let host: UndoHost
        var undo: UndoManager { coordinator.document!.undoManager }

        init(_ document: DocumentModel, in host: UndoHost = UndoHost(frame: .zero)) {
            self.host = host
            coordinator = NativeCodeEditorView.Coordinator(text: .constant(""), gutterData: GutterData())
            view.isRichText = false
            view.allowsUndo = true
            view.string = document.content
            view.editorCoordinator = coordinator
            view.delegate = coordinator
            host.addSubview(view)
            coordinator.textView = view
            coordinator.documentText = document.content
            coordinator.document = document
        }

        func type(_ text: String, at location: Int) {
            view.setSelectedRange(NSRange(location: location, length: 0))
            view.insertText(text, replacementRange: .none)
        }
    }

    private final class UndoHost: NSView {
        let manager = UndoManager()
        override var undoManager: UndoManager? { manager }
    }

    /// Makes edits that never delete a mark, so every mark must survive.
    private final class Marks {
        private var used: Set<Unicode.Scalar> = []
        private var undone: Set<Unicode.Scalar> = []
        private var count: UInt32 = 0

        func next() -> String {
            let mark = Unicode.Scalar(0x4E00 + count)!
            count += 1
            used.insert(mark)
            return String(mark)
        }

        func edit(_ text: String, using random: inout Seeded) -> (range: NSRange, text: String) {
            (place(in: text, using: &random), next() + (Bool.random(using: &random) ? "\n" : ""))
        }

        /// A place to edit, and perhaps some text to replace there.
        func place(in text: String, using random: inout Seeded) -> NSRange {
            let characters = Array(text)
            let start = Int.random(in: 0...characters.count, using: &random)
            var end = min(characters.count, start + (Bool.random(using: &random) ? Int.random(in: 0...20, using: &random) : 0))
            if let mark = characters[start..<end].firstIndex(where: { $0.unicodeScalars.contains(where: Self.isMark) }) { end = mark }
            let location = String(characters[..<start]).utf16.count
            return NSRange(location: location, length: String(characters[start..<end]).utf16.count)
        }

        func apply(to text: String, using random: inout Seeded) -> String {
            var text = text
            for _ in 0..<Int.random(in: 1...3, using: &random) {
                let edit = edit(text, using: &random)
                text = (text as NSString).replacingCharacters(in: edit.range, with: edit.text)
            }
            return text
        }

        func check(in text: String, _ message: String, line: UInt = #line) {
            let lost = used.subtracting(text.unicodeScalars)
            XCTAssertTrue(lost.isEmpty, "\(lost) lost, \(message)", line: line)
        }

        /// Undo may take out what one text had and the other has not.
        func move(from old: String, to new: String) {
            let gone = used.intersection(old.unicodeScalars).subtracting(new.unicodeScalars)
            undone.formUnion(gone)
            used.subtract(gone)
        }

        /// What came back counts again.
        func restore(in text: String) {
            let back = undone.intersection(text.unicodeScalars)
            used.formUnion(back)
            undone.subtract(back)
        }

        func forget(_ mark: String) { used.subtract(mark.unicodeScalars) }

        func forget(notIn text: String) { used.formIntersection(text.unicodeScalars) }

        private static func isMark(_ scalar: Unicode.Scalar) -> Bool { (0x4E00..<0xA000).contains(scalar.value) }
    }

    /// The same order on every run, so a failure can be repeated from its seed.
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}

private extension NSRange {
    static let none = NSRange(location: NSNotFound, length: 0)
}
