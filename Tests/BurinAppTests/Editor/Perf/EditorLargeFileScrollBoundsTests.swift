import AcceptanceSupport
import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class EditorLargeFileScrollBoundsTests: XCTestCase {
    /// A Windows-authored, tab-indented file with emoji behind a license header:
    /// the status bar, Go to Line, LSP positions, and the Tab key must all count
    /// in the editor's own UTF-16 units, and stay fast at 20k lines.
    func testLargeCRLFFilePositionsAndIndentationMatchTheEditor() throws {
        let header = String(repeating: "// Copyright 2026 The Authors. Licensed under the Apache License 2.0.\r\n", count: 4)
        let body = (1...20_000).map { "export const v\($0) = {\r\n\tlabel: \"café 🚀\",\r\n};\r\n" }.joined()
        let harness = EditorLargeFileHarness(content: header + body, language: "typescript")
        // Only an editor in a window tells where its caret is.
        harness.installOffscreenWindow(scrollers: .overlay)
        defer { harness.closeHostWindow() }
        let starts = NativeEditorSelectionEngine.lineStarts(in: harness.textView.string as NSString)
        XCTAssertEqual(harness.coordinator.effectiveIndent, "\t", "Tab inserts the file's own indent")

        let cursor = MutexBox<(line: Int, column: Int)?>(initialState: nil)
        let observer = NotificationCenter.default.addObserver(forName: .editorCursorMoved, object: nil, queue: nil) { note in
            cursor.withLock { $0 = (note.userInfo?["line"] as? Int ?? 0, note.userInfo?["column"] as? Int ?? 0) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let line = 50_000
        harness.textView.setSelectedRange(NSRange(location: starts[line - 1] + 8, length: 0))
        XCTAssertEqual(cursor.withLock { $0?.line }, line)
        XCTAssertEqual(cursor.withLock { $0?.column }, 9)

        let clock = ContinuousClock()
        let started = clock.now
        let lsp = harness.textView.lspPosition(at: starts[line - 1] + 8)
        XCTAssertLessThan(started.duration(to: clock.now), .milliseconds(250), "completion position must not stall typing")
        XCTAssertEqual(lsp.line, line - 1)
        XCTAssertEqual(lsp.character, 8)

        NotificationCenter.default.post(name: .editorScrollToLine, object: nil, userInfo: ["line": 60_000])
        XCTAssertEqual(harness.textView.selectedRange().location, starts[60_000 - 1], "Go to Line lands on the line's first character")
    }

    func testLargeHarnScrollClampsAtDocumentBottom() throws {
        let content = try loadFixture(minimumLineCount: 3_500)
        let harness = EditorLargeFileHarness(content: content)

        harness.renderFirstScreen()
        harness.scrollDown(lines: 3_500)
        harness.forceOverscrollPastBottomWithoutViewportSync()

        XCTAssertLessThanOrEqual(
            harness.currentScrollOffsetY,
            harness.maxScrollOffsetY + 1,
            "Editor should clamp the clip view to the last valid scroll offset"
        )
        XCTAssertLessThanOrEqual(
            harness.visibleMaxY,
            harness.documentHeight + 1,
            "Visible viewport should never extend past the document height"
        )
        XCTAssertLessThanOrEqual(
            harness.lastLineGapToVisibleBottom,
            48,
            "Bottom scroll position should keep the final line close to the viewport bottom"
        )
    }

    /// Dragging the scroll bar right after opening, before the main loop has
    /// run again: most of the file has no layout yet.
    func testJumpInAHugeFileShowsTheLinesThatPositionStandsFor() {
        let count = 50_000
        let content = (1...count).map { "    let value\($0) = compute(\($0))" }.joined(separator: "\n")
        for fraction in [1.0, 0.5, 0.9] {
            let harness = EditorLargeFileHarness(content: content)
            harness.renderFirstScreen()
            let target = harness.maxScrollOffsetY * fraction

            harness.setScrollOffsetY(target)
            assertScreenIsFull(of: harness, bottomLine: Int(Double(count) * fraction), "first frame at \(fraction)")

            // The rest of the layout must not move those lines.
            let bottomLine = harness.visibleLines.upperBound
            harness.finishLayout()
            XCTAssertEqual(harness.visibleLines.upperBound, bottomLine, accuracy: 1, "after layout at \(fraction)")
            XCTAssertEqual(harness.currentScrollOffsetY, target, accuracy: harness.maxScrollOffsetY * 0.01)
        }
    }

    /// An agent edits above the screen while the rest of the file is laid out.
    func testAnEditAboveTheScreenDoesNotMoveTheTextOnScreen() {
        let content = (1...50_000).map { "    let value\($0) = compute(\($0))" }.joined(separator: "\n")
        let harness = EditorLargeFileHarness(content: content)
        harness.renderFirstScreen()
        harness.setScrollOffsetY(harness.maxScrollOffsetY / 2)
        let topLine = harness.firstVisibleText
        XCTAssertNotNil(harness.unlaidCharacter)

        harness.insert("// a longer note than one line of code\n// and another\n// and a third\n", at: 0)
        XCTAssertNotNil(harness.unlaidCharacter)
        XCTAssertEqual(harness.firstVisibleText, topLine, "right after the edit")
        harness.finishLayout()
        XCTAssertEqual(harness.firstVisibleText, topLine, "after layout")
    }

    /// A rename changes many places at once, above, on and below the screen.
    func testChangesInManyPlacesDoNotMoveTheTextOnScreen() {
        let lines = (1...50_000).map { "    let value\($0) = compute(\($0))" }
        for isLaidOut in [false, true] {
            for changesTopLine in [false, true] {
                let harness = EditorLargeFileHarness(content: lines.joined(separator: "\n"))
                harness.renderFirstScreen()
                if isLaidOut { harness.finishLayout() }
                harness.setScrollOffsetY(harness.maxScrollOffsetY / 2)
                let top = harness.visibleLines.lowerBound - 1
                var changed = lines
                changed[10] += "\n// one\n// two\n// three"
                changed[20] = "// shorter"
                if changesTopLine { changed[top] += " // renamed" }
                changed[top + 5] += "\n// below"

                harness.coordinator.takeDocumentText(changed.joined(separator: "\n"))
                XCTAssertTrue(harness.textView.string == changed.joined(separator: "\n"), "the text is wrong")
                let expected = changed[top] + "\n"
                let name = "laid out \(isLaidOut), top line changed \(changesTopLine)"
                XCTAssertEqual(harness.firstVisibleText, expected, "right after, \(name)")
                harness.finishLayout()
                XCTAssertEqual(harness.firstVisibleText, expected, "after layout, \(name)")
            }
        }
    }

    func testTypingOffScreenBringsTheCaretIntoViewWhileLayoutIsUnfinished() {
        let content = (1...50_000).map { "    let value\($0) = compute(\($0))" }.joined(separator: "\n")
        let harness = EditorLargeFileHarness(content: content)
        harness.renderFirstScreen()
        harness.setScrollOffsetY(harness.maxScrollOffsetY / 2)
        harness.textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertNotNil(harness.unlaidCharacter)
        harness.textView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        TestWait.until("the caret's line on screen", lastSeen: "\(harness.visibleLines)") { harness.visibleLines.lowerBound == 1 }
    }

    /// A busy Mac can spend a jump's whole time allowance at once, and the steps
    /// of a scroll bar drag get only 2 ms.
    func testAJumpShowsTheRightLinesHoweverLittleItCanLayOut() {
        let count = 50_000
        let content = (1...count).map { "    let value\($0) = compute(\($0))" }.joined(separator: "\n")
        for budget in [0, 0.002, 0.025] {
            for fraction in [0.3, 0.5, 0.9, 1] {
                let harness = EditorLargeFileHarness(content: content)
                harness.documentView.longestJump = budget
                harness.renderFirstScreen()
                harness.setScrollOffsetY(harness.maxScrollOffsetY * fraction)
                let jump = "\(budget * 1000) ms, to \(fraction)"
                let lines = harness.visibleLines
                // The screen is about 56 lines tall.
                XCTAssertEqual(lines.upperBound, Int(Double(count - 56) * fraction) + 56, accuracy: 30, jump)
                harness.finishLayout()
                XCTAssertNil(harness.unlaidCharacter)
                XCTAssertEqual(harness.visibleLines.upperBound, lines.upperBound, accuracy: 1, "after layout, \(jump)")
            }
        }
    }

    /// Requests to show some text can come just after an edit, while the text
    /// below it still waits for layout. None may be lost.
    func testShowingTextJustAfterAnEditIsNeverLost() throws {
        let content = (1...50_000).map { "    let value\($0) = compute(\($0))" }.joined(separator: "\n")
        let actions: [(String, (EditorLargeFileHarness) -> Int)] = [
            ("typing above", { harness in
                harness.textView.setSelectedRange(NSRange(location: 10, length: 0))
                harness.textView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
                return 10
            }),
            ("typing several lines below", { harness in
                harness.textView.setSelectedRange(NSRange(location: 1_500_000, length: 0))
                harness.textView.insertText("x\ny\nz", replacementRange: NSRange(location: NSNotFound, length: 0))
                return 1_500_005
            }),
            ("a find match after a replacement", { harness in
                harness.insert("replaced", at: 0)
                NotificationCenter.default.post(name: .scrollToFindMatch, object: nil, userInfo: [
                    "range": NSRange(location: 1_200_000, length: 5), "allRanges": [NSRange(location: 1_200_000, length: 5)]
                ])
                return 1_200_000
            }),
            ("a selection set in the middle of an edit", { harness in
                harness.textView.replaceCharacters(in: NSRange(location: 0, length: 0), with: "replaced")
                harness.textView.scrollRangeToVisible(NSRange(location: 1_200_000, length: 0))
                harness.textView.didChangeText()
                return 1_200_000
            }),
            ("a cursor added after typing", { harness in
                harness.textView.setSelectedRange(NSRange(location: 700_000, length: 0))
                harness.textView.insertText("a needle here", replacementRange: NSRange(location: NSNotFound, length: 0))
                harness.textView.textStorage?.replaceCharacters(in: NSRange(location: 1_300_000, length: 0), with: "needle")
                harness.textView.setBurinSelectedRanges([NSRange(location: 700_002, length: 6)])
                harness.coordinator.addNextOccurrence(in: harness.textView)
                return 1_300_000
            }),
            ("undo", { harness in
                harness.textView.setSelectedRange(NSRange(location: 40, length: 0))
                harness.textView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
                harness.textView.breakUndoCoalescing()
                harness.setScrollOffsetY(harness.maxScrollOffsetY / 2)
                XCTAssertNotNil(harness.textView.undoManager)
                harness.textView.undoManager?.undo()
                return 40
            })
        ]
        for (name, act) in actions {
            let harness = EditorLargeFileHarness(content: content)
            let window = NSWindow(contentRect: harness.scrollView.frame, styleMask: .titled, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = harness.scrollView
            harness.documentView.longestJump = 0
            harness.renderFirstScreen()
            harness.setScrollOffsetY(harness.maxScrollOffsetY / 2)
            XCTAssertNotNil(harness.unlaidCharacter)
            let target = act(harness)
            XCTAssertTrue(harness.isOnScreen(target), "\(name): right away")
            harness.finishLayout()
            XCTAssertNil(harness.unlaidCharacter)
            XCTAssertTrue(harness.isOnScreen(target), "\(name): after layout")
            window.contentView = nil
        }
    }

    /// Layout finished outside the queued slices, and the reader moved on.
    func testAQueuedLayoutSliceDoesNotPullTheReaderBack() {
        let content = (1...20_000).map { "    let value\($0) = compute(\($0))" }.joined(separator: "\n")
        let harness = EditorLargeFileHarness(content: content)
        harness.renderFirstScreen()
        harness.setScrollOffsetY(harness.maxScrollOffsetY / 2)
        XCTAssertNotNil(harness.unlaidCharacter)
        harness.layOutWholeFile()
        XCTAssertNil(harness.unlaidCharacter)

        harness.setScrollOffsetY(1000)
        let place = TestWait.steady("the scroll place", turns: 30) { harness.currentScrollOffsetY }
        XCTAssertEqual(place, 1000, accuracy: 1)
    }

    /// Wrapped lines and folds make position and line number drift apart.
    func testDraggingThroughWrappedAndFoldedTextNeverShowsABlankScreen() {
        let count = 50_000
        let filler = String(repeating: "wrapped words ", count: 20)
        let content = (1...count).map { $0 % 40 == 0 ? "// \($0) \(filler)" : "let value\($0) = \($0)" }.joined(separator: "\n")
        let harness = EditorLargeFileHarness(content: content)
        harness.renderFirstScreen()
        harness.fold([(100, 2_000), (20_000, 30_000)])
        // A new width drops the layout that folding just finished.
        harness.setWidth(1_000)
        XCTAssertNotNil(harness.unlaidCharacter)

        for step in 1...60 {
            harness.setScrollOffsetY(harness.maxScrollOffsetY * CGFloat(step) / 60)
            XCTAssertGreaterThan(harness.visibleLines.count, 10, "step \(step)")
            XCTAssertLessThanOrEqual(harness.lastVisibleLineGap, 48, "step \(step)")
        }
        XCTAssertEqual(harness.visibleLines.upperBound, count, "the end of the drag shows the end of the file")
        harness.finishLayout()
        XCTAssertEqual(harness.visibleLines.upperBound, count)
        XCTAssertLessThanOrEqual(harness.lastLineGapToVisibleBottom, 48)
    }

    /// TextKit lays out text by itself when the Mac is idle. The document's
    /// height is then still a guess until the editor's next turn.
    func testTheEndOfTheScrollBarIsTheEndOfTheFileOnceLayoutIsDone() {
        for isScrolledFirst in [false, true] {
            let harness = EditorLargeFileHarness(content: Self.wrappedContent)
            harness.renderFirstScreen()
            XCTAssertNotNil(harness.unlaidCharacter)
            if isScrolledFirst { harness.setScrollOffsetY(harness.maxScrollOffsetY) }
            harness.layOutWholeFile()
            if !isScrolledFirst { harness.setScrollOffsetY(harness.maxScrollOffsetY) }
            harness.finishLayout()
            XCTAssertEqual(harness.visibleLines.upperBound, Self.wrappedLineCount, "scrolled first: \(isScrolledFirst)")
            XCTAssertLessThanOrEqual(harness.lastLineGapToVisibleBottom, 48)
        }
    }

    /// A jump scrolls to where TextKit guesses the text is. Laying out the
    /// screen there can move the last lines up and leave empty space below.
    func testAJumpToTheEndLeavesNoEmptySpaceBelowTheText() {
        let words = ["let", "value", "= configuration", "// a longer remark about this line", "}"]
        let mixed = (1...3_500).map { line in
            String(repeating: " ", count: line % 9) + words[0..<(line % words.count + 1)].joined(separator: " ")
        }
        let shortThenLong = (1...3_500).map { $0 < 900 ? "}" : "let value\($0) = configuration.value(at: \($0))" }
        let longThenShort = (1...3_500).map { $0 < 900 ? "let value\($0) = configuration.value(at: \($0))" : "}" }
        let wide = "// " + String(repeating: "wrapped words ", count: 20)
        let wrapped = (1...3_500).map { $0 > 3_400 && $0 % 9 == 0 ? wide : "let value\($0) = \($0)" }
        for (name, lines) in [
            ("mixed", mixed),
            ("short, then long", shortThenLong),
            ("long, then short", longThenShort),
            ("wrapped near the end", wrapped)
        ] {
            for end in ["", "\n"] {
                let harness = EditorLargeFileHarness(content: lines.joined(separator: "\n") + end)
                harness.renderFirstScreen()
                XCTAssertNotNil(harness.unlaidCharacter, "the jump must reach text without layout")
                harness.scrollDown(lines: .max)
                let message = "\(name), \(end.isEmpty ? "no " : "")newline at the end"
                XCTAssertLessThanOrEqual(harness.lastLineGapToVisibleBottom, 48, message)
                XCTAssertTrue(harness.isOnScreen(harness.textView.string.utf16.count - 1), message)
                harness.finishLayout()
                XCTAssertLessThanOrEqual(harness.lastLineGapToVisibleBottom, 48, "later, \(message)")
            }
        }
    }

    /// Folding lays the whole file out at once, which moves the text on screen
    /// when lines above it are hidden or their heights were only estimated.
    func testFoldingKeepsTheTextOnScreenInPlace() {
        let filler = String(repeating: "wrapped words ", count: 20)
        let content = (1...50_000).map { $0 % 40 == 0 ? "// \($0) \(filler)" : "let value\($0) = \($0)" }.joined(separator: "\n")
        for (name, isLaidOut, fold, top) in [
            ("below the screen, during layout", false, (40_000, 41_000), nil),
            ("above the screen, during layout", false, (100, 2_000), nil),
            ("above the screen, after layout", true, (100, 2_000), nil),
            // What was on screen is hidden, so the fold's first line takes its place.
            ("around the screen", true, (24_001, 26_000), "let value24001 = 24001\n")
        ] {
            let harness = EditorLargeFileHarness(content: content)
            harness.renderFirstScreen()
            if isLaidOut { harness.finishLayout() }
            harness.setScrollOffsetY(harness.maxScrollOffsetY / 2)
            XCTAssertEqual(harness.unlaidCharacter == nil, isLaidOut, name)
            let topLine = top ?? harness.firstVisibleText

            harness.fold([fold])
            XCTAssertEqual(harness.firstVisibleText, topLine, "right after folding \(name)")
            let laterTopLine = TestWait.steady("the top line", turns: 30) { harness.firstVisibleText }
            XCTAssertEqual(laterTopLine, topLine, "later, folding \(name)")

            // The next edit must not bring back the place held while folding.
            harness.setScrollOffsetY(harness.maxScrollOffsetY / 4)
            harness.finishLayout()
            let newTopLine = harness.firstVisibleText
            XCTAssertNotEqual(newTopLine, topLine)
            harness.insert("// ", at: 0)
            harness.finishLayout()
            XCTAssertEqual(harness.firstVisibleText, newTopLine, "an edit after folding \(name)")
        }
    }

    private func assertScreenIsFull(of harness: EditorLargeFileHarness, bottomLine: Int, _ message: String) {
        XCTAssertEqual(harness.visibleLines.upperBound, bottomLine, accuracy: 60, message)
        XCTAssertGreaterThan(harness.visibleLines.count, 50, message)
        XCTAssertLessThanOrEqual(harness.lastVisibleLineGap, 48, message)
    }

    func testLargeHarnWindowActivationResyncClampsViewport() throws {
        let content = try loadFixture(minimumLineCount: 3_500)
        let harness = EditorLargeFileHarness(content: content)

        harness.renderFirstScreen()
        harness.scrollDown(lines: 3_500)
        harness.forceOverscrollPastBottomWithoutViewportSync()
        harness.refreshViewportAfterWindowActivation()

        XCTAssertLessThanOrEqual(
            harness.currentScrollOffsetY,
            harness.maxScrollOffsetY + 1,
            "Window-activation refresh should clamp the clip view back into bounds"
        )
        XCTAssertLessThanOrEqual(
            harness.lastLineGapToVisibleBottom,
            48,
            "Window-activation refresh should keep the final line near the viewport bottom"
        )
    }

    func testLargeHarnWindowActivationRestoresSavedBottomViewport() throws {
        let content = try loadFixture(minimumLineCount: 3_500)
        let harness = EditorLargeFileHarness(content: content)

        harness.renderFirstScreen()
        harness.scrollDown(lines: 3_500)
        let bottomOffset = harness.currentScrollOffsetY

        // Simulate AppKit trying to reveal the insertion point while the
        // text view changes first-responder state during window activation.
        harness.simulateResponderScrollJump(to: bottomOffset * 0.5)
        harness.refreshViewportAfterWindowActivation()

        XCTAssertEqual(
            harness.currentScrollOffsetY,
            bottomOffset,
            accuracy: 1,
            "Window activation should restore the user's pre-deactivation viewport"
        )
        XCTAssertLessThanOrEqual(
            harness.lastLineGapToVisibleBottom,
            48,
            "Restoring the saved viewport should keep the final line near the viewport bottom"
        )
        XCTAssertEqual(
            harness.verticalScrollerFloatValue,
            harness.expectedVerticalScrollerFloatValue,
            accuracy: 0.02,
            "Scroller chrome should stay synchronized with the clamped clip-view position"
        )
    }

    func testLargeHarnWindowActivationDoesNotGrowDocumentHeight() throws {
        let content = try loadFixture(minimumLineCount: 3_500)
        let harness = EditorLargeFileHarness(content: content)

        harness.renderFirstScreen()
        harness.scrollDown(lines: 3_500)
        let baselineHeight = harness.documentHeight

        harness.refreshViewportAfterWindowActivation()
        harness.refreshViewportAfterWindowActivation()

        XCTAssertEqual(
            harness.documentHeight,
            baselineHeight,
            accuracy: 1,
            "Activation refreshes should not grow the document height for a stable file"
        )
        XCTAssertLessThanOrEqual(
            harness.currentScrollOffsetY,
            harness.maxScrollOffsetY + 1,
            "Activation refreshes should keep the clip view clamped to the document height"
        )
    }

    // MARK: - Leaving the window and coming back

    private static let wrappedLineCount = 20_000
    private static let wrappedContent = (1...wrappedLineCount).map {
        $0 % 40 == 0 ? "// \($0) " + String(repeating: "wrapped words ", count: 20) : "let value\($0) = \($0)"
    }.joined(separator: "\n")

    func testLeavingTheWindowAndComingBackKeepsTheTextOnScreen() {
        for (isLaidOut, fraction, scrollers) in [
            (true, 0.5, NSScroller.Style.legacy), (true, 1.0, .overlay), (false, 0.5, .overlay), (false, 1.0, .legacy)
        ] {
            let name = "\(isLaidOut ? "after" : "during") layout, at \(fraction)"
            let harness = EditorLargeFileHarness(content: Self.wrappedContent)
            defer { harness.closeHostWindow() }
            harness.installOffscreenWindow(scrollers: scrollers)
            harness.renderFirstScreen()
            if isLaidOut { harness.finishLayout() }
            harness.setScrollOffsetY(harness.maxScrollOffsetY * fraction)
            XCTAssertEqual(harness.unlaidCharacter == nil, isLaidOut, name)
            let top = harness.screenTop

            harness.simulateWindowFocusDidResign()
            if isLaidOut { harness.waitForFocusToSettle { assertTop(of: harness, is: top, "focus lost, \(name)") } }
            harness.simulateWindowFocusDidBecome()
            harness.waitForFocusToSettle { assertTop(of: harness, is: top, "focus back, \(name)") }
            harness.finishLayout { assertTop(of: harness, is: top, "while the file is laid out, \(name)") }
            let height = harness.documentHeight
            assertTop(of: harness, is: top, "the file is laid out, \(name)")

            // The caret is on line 1, and AppKit likes to scroll to it.
            for _ in 0..<3 {
                harness.hostWindow?.makeFirstResponder(nil)
                harness.simulateWindowFocusDidResign()
                harness.hostWindow?.makeFirstResponder(harness.textView)
                harness.simulateWindowFocusDidBecome()
            }
            harness.waitForFocusToSettle { assertTop(of: harness, is: top, "several times, \(name)") }
            XCTAssertEqual(harness.documentHeight, height, accuracy: 1, name)
        }
    }

    /// A flick still coasts when another window comes to the front, and a window
    /// behind another one scrolls too.
    func testScrollingWhileTheWindowLosesFocusIsNotUndone() {
        for scrollers in [NSScroller.Style.overlay, .legacy] {
            let harness = EditorLargeFileHarness(content: Self.wrappedContent)
            defer { harness.closeHostWindow() }
            harness.installOffscreenWindow(scrollers: scrollers)
            harness.renderFirstScreen()
            harness.finishLayout()
            harness.setScrollOffsetY(100_000)

            harness.simulateWindowFocusDidResign()
            harness.setScrollOffsetY(100_400)
            harness.waitForFocusToSettle()
            XCTAssertEqual(harness.currentScrollOffsetY, 100_400, accuracy: 1, "right after losing focus")

            harness.setScrollOffsetY(200_000)
            harness.simulateWindowFocusDidBecome()
            harness.setScrollOffsetY(200_400)
            let top = harness.screenTop
            harness.waitForFocusToSettle { assertTop(of: harness, is: top, "getting it back") }
            XCTAssertNil(harness.unlaidCharacter, "a change of focus must not lay the file out again")
            XCTAssertEqual(harness.currentScrollOffsetY, 200_400, accuracy: 1, "right after getting it back")
        }
    }

    /// The view can be past its end, bouncing back, when focus changes.
    func testFocusChangesPastTheEndStopAtTheEnd() {
        for scrollers in [NSScroller.Style.overlay, .legacy] {
            let harness = EditorLargeFileHarness(content: Self.wrappedContent)
            defer { harness.closeHostWindow() }
            harness.installOffscreenWindow(scrollers: scrollers)
            harness.renderFirstScreen()
            harness.finishLayout()
            harness.forceOverscrollPastBottomWithoutViewportSync()
            harness.simulateWindowFocusDidResign()
            harness.simulateWindowFocusDidBecome()
            harness.waitForFocusToSettle()
            XCTAssertNil(harness.unlaidCharacter, "a change of focus must not lay the file out again")
            XCTAssertEqual(harness.currentScrollOffsetY, harness.maxScrollOffsetY, accuracy: 1)
            XCTAssertEqual(harness.visibleLines.upperBound, Self.wrappedLineCount)
        }
    }

    /// Plugging in a mouse gives every open editor a scroll bar that takes up
    /// width, and unplugging it takes that away. The text follows at once, not
    /// when the window next gets focus.
    func testAnotherKindOfScrollBarKeepsTheTextOnScreen() {
        let harness = EditorLargeFileHarness(content: Self.wrappedContent)
        defer { harness.closeHostWindow() }
        harness.installOffscreenWindow(scrollers: .overlay)
        harness.renderFirstScreen()
        harness.finishLayout()
        harness.setScrollOffsetY(200_000)
        let top = harness.screenTop
        for (scrollers, name) in [(NSScroller.Style.legacy, "one that takes up width"), (.overlay, "one that does not")] {
            harness.scrollView.scrollerStyle = scrollers
            harness.scrollView.layoutSubtreeIfNeeded()
            XCTAssertEqual(harness.scrollView.contentView.frame.width < harness.scrollView.frame.width, scrollers == .legacy, name)
            XCTAssertEqual(harness.documentView.frame.width, harness.scrollView.contentView.bounds.width, accuracy: 1, name)
            assertTop(of: harness, is: top, "right after, \(name)")
            harness.finishLayout { assertTop(of: harness, is: top, "during layout, \(name)") }
            assertTop(of: harness, is: top, "after layout, \(name)")
        }
    }

    /// A person sees the text on screen. Its position counts from the top of the
    /// file, so it is an estimate until the text above is laid out.
    private func assertTop(
        of harness: EditorLargeFileHarness, is expected: (text: String, offset: CGFloat), _ message: String, line: UInt = #line
    ) {
        let top = harness.screenTop
        XCTAssertEqual(top.text, expected.text, message, line: line)
        XCTAssertEqual(top.offset, expected.offset, accuracy: 1, message, line: line)
    }

    func testLargeHarnMakeFirstResponderDoesNotReopenExpandedRange() throws {
        try InteractiveWindowTestSupport.requireRealWindowHost()
        let content = try loadFixture(minimumLineCount: 3_500)
        let harness = EditorLargeFileHarness(content: content)
        defer { harness.closeHostWindow() }

        _ = harness.installHostWindow()
        harness.renderFirstScreen()
        harness.scrollDown(lines: 3_500)
        harness.forceOverscrollPastBottomWithoutViewportSync(extra: 3200)
        _ = harness.hostWindow?.makeFirstResponder(harness.textView)

        XCTAssertLessThanOrEqual(
            harness.currentScrollOffsetY,
            harness.maxScrollOffsetY + 1,
            "becomeFirstResponder should not clamp past end-of-document"
        )
    }

    func testLargeHarnResponderTransitionBlocksSystemScrollJumps() throws {
        let content = try loadFixture(minimumLineCount: 3_500)
        let harness = EditorLargeFileHarness(content: content)

        harness.renderFirstScreen()
        harness.scrollDown(lines: 3_500)
        let bottomOffset = harness.currentScrollOffsetY

        harness.simulateResponderScrollJump(to: bottomOffset * 0.5)

        XCTAssertEqual(
            harness.currentScrollOffsetY,
            bottomOffset,
            accuracy: 1,
            "Responder transition guard should reject non-user scroll jumps while focus is transitioning"
        )

        // Positions in text without layout are estimates; a jump there lands on
        // the row the estimate stands for, not on the exact point.
        harness.finishLayout()
        harness.setScrollOffsetY(bottomOffset * 0.5)

        // On a busy machine the jump shows the line that position stands for,
        // and its final position is known only once the file is laid out.
        harness.finishLayout()
        XCTAssertEqual(
            harness.currentScrollOffsetY,
            bottomOffset * 0.5,
            accuracy: 20, // one line
            "Ordinary scroll position changes should still work outside responder transitions"
        )
    }

    private func loadFixture(minimumLineCount: Int) throws -> String {
        let url = try repositoryRoot()
            .appendingPathComponent("Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn")
        let content = try String(contentsOf: url, encoding: .utf8)
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        guard !lines.isEmpty else { return content }

        var expanded: [Substring] = []
        while expanded.count < minimumLineCount {
            expanded.append(contentsOf: lines)
        }

        return expanded.prefix(minimumLineCount).joined(separator: "\n")
    }

    private func repositoryRoot() throws -> URL {
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

        while !fm.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            let parent = dir.deletingLastPathComponent()
            guard parent.path != dir.path else {
                throw NSError(domain: "EditorLargeFileScrollBoundsTests", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not locate repository root from \(#filePath)"
                ])
            }
            dir = parent
        }

        return dir
    }
}
