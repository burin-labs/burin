//
//  AtMentionTests.swift
//  burin
//
//  Tests for @ mention autocomplete via MentionAutocompleteManager.
//

import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class AtMentionTests: XCTestCase {

    // MARK: - @ Detection Logic Tests

    func testDetectsAtAtEndOfInput() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Fix the bug in @")
        XCTAssertTrue(manager.isVisible, "Should show popup when @ is at end of input")
        XCTAssertEqual(manager.query, "", "Query should be empty when @ is at the end")
    }

    func testDetectsAtWithQueryAtEnd() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Look at @Main")
        XCTAssertTrue(manager.isVisible, "Should show popup for @Main")
        XCTAssertEqual(manager.query, "Main", "Query should be 'Main'")
    }

    func testDoesNotMatchAtFollowedBySpace() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "email me @ home")
        XCTAssertFalse(manager.isVisible, "Should not show popup when @ is followed by space")
    }

    func testDoesNotMatchAtInMiddleWithSpace() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Check @file.swift and fix it")
        XCTAssertFalse(manager.isVisible, "Should not show popup when last @ mention is completed with a space")
    }

    func testNoAtInInput() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Fix the bug please")
        XCTAssertFalse(manager.isVisible, "Should not show popup when there is no @")
    }

    func testMultipleAtSignsUsesLast() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Check @old.swift and @new")
        XCTAssertTrue(manager.isVisible, "Should show popup for latest @")
        XCTAssertEqual(manager.query, "new", "Query should be from the last @ sign")
    }

    func testAtWithNewlineDoesNotMatch() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Fix @file\nmore text")
        XCTAssertFalse(manager.isVisible, "Should not show popup when @ is followed by newline")
    }

    // MARK: - URL Detection Tests

    func testDetectsURLMention() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Check @https://example.com")
        XCTAssertTrue(manager.isVisible)
        XCTAssertEqual(manager.results.count, 1)
        XCTAssertEqual(manager.results.first?.kind, .url)
        XCTAssertEqual(manager.results.first?.displayName, "https://example.com")
    }

    func testDetectsHTTPURLMention() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "@http://localhost:3000")
        XCTAssertTrue(manager.isVisible)
        XCTAssertEqual(manager.results.first?.kind, .url)
    }

    // MARK: - Path Detection Tests

    func testDetectsAbsolutePathMention() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Look at @/tmp")
        XCTAssertTrue(manager.isVisible)
        // /tmp exists and is a directory, so should show path completion results
        XCTAssertTrue(manager.results.allSatisfy { $0.kind == .path })
    }

    func testDetectsTildePathMention() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Check @~/")
        XCTAssertTrue(manager.isVisible)
        XCTAssertTrue(manager.results.allSatisfy { $0.kind == .path })
    }

    // MARK: - Selection Tests

    func testSelectResultReplacesAtQuery() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Look at @Main")

        // Manually add a result for testing
        let result = MentionResult(
            id: "/project/MainApp.swift",
            displayName: "MainApp.swift",
            detail: "project",
            kind: .file,
            score: 100,
            matchedIndices: []
        )
        manager.results = [result]

        var text = "Look at @Main"
        manager.selectResult(at: 0, inputText: &text)
        XCTAssertEqual(text, "Look at @MainApp.swift ")
        XCTAssertEqual(manager.attachedMentions.count, 1)
        XCTAssertEqual(manager.attachedMentions.first?.id, "/project/MainApp.swift")
        XCTAssertFalse(manager.isVisible, "Popup should dismiss after selection")
    }

    func testSelectResultDoesNotDuplicateAttachments() {
        let manager = MentionAutocompleteManager()
        let result = MentionResult(
            id: "/project/file.swift",
            displayName: "file.swift",
            detail: "project",
            kind: .file,
            score: 100,
            matchedIndices: []
        )
        manager.results = [result]

        var text1 = "@file"
        manager.selectResult(at: 0, inputText: &text1)
        var text2 = "@file"
        manager.selectResult(at: 0, inputText: &text2)

        XCTAssertEqual(manager.attachedMentions.count, 1, "Should not duplicate attachments")
    }

    func testMoveSelection() {
        let manager = MentionAutocompleteManager()
        manager.results = [
            MentionResult(id: "a", displayName: "a", detail: "", kind: .file, score: 1, matchedIndices: []),
            MentionResult(id: "b", displayName: "b", detail: "", kind: .file, score: 1, matchedIndices: []),
            MentionResult(id: "c", displayName: "c", detail: "", kind: .file, score: 1, matchedIndices: [])
        ]
        manager.selectedIndex = 0

        manager.moveSelection(by: 1)
        XCTAssertEqual(manager.selectedIndex, 1)

        manager.moveSelection(by: 1)
        XCTAssertEqual(manager.selectedIndex, 2)

        // Should clamp at end
        manager.moveSelection(by: 1)
        XCTAssertEqual(manager.selectedIndex, 2)

        manager.moveSelection(by: -1)
        XCTAssertEqual(manager.selectedIndex, 1)

        // Should clamp at start
        manager.moveSelection(by: -5)
        XCTAssertEqual(manager.selectedIndex, 0)
    }

    // MARK: - Attachment Tests

    func testRemoveAttachment() {
        let manager = MentionAutocompleteManager()
        let attachment = MentionAttachment(id: "/project/file.swift", displayName: "file.swift", kind: .file)
        manager.attachedMentions = [attachment]

        manager.removeAttachment(attachment)
        XCTAssertTrue(manager.attachedMentions.isEmpty)
    }

    func testClearAttachments() {
        let manager = MentionAutocompleteManager()
        manager.attachedMentions = [
            MentionAttachment(id: "a", displayName: "a", kind: .file),
            MentionAttachment(id: "b", displayName: "b", kind: .url)
        ]

        manager.clearAttachments()
        XCTAssertTrue(manager.attachedMentions.isEmpty)
    }

    func testBuildAttachmentTextForURL() {
        let manager = MentionAutocompleteManager()
        manager.attachedMentions = [
            MentionAttachment(id: "https://example.com", displayName: "https://example.com", kind: .url)
        ]

        let text = manager.buildAttachmentText()
        XCTAssertTrue(text.contains("[Attached URL: https://example.com]"))
    }

    // MARK: - buildAttachmentText Tests

    func testBuildAttachmentTextForFile() throws {
        let tmp = NSTemporaryDirectory() + "mention-test-\(UUID().uuidString).swift"
        try "func hello() {}".write(toFile: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: tmp) }

        let manager = MentionAutocompleteManager()
        let name = URL(fileURLWithPath: tmp).lastPathComponent
        manager.attachedMentions = [
            MentionAttachment(id: tmp, displayName: name, kind: .file)
        ]

        let text = manager.buildAttachmentText()
        XCTAssertTrue(text.contains("--- File: \(name) ---"))
        XCTAssertTrue(text.contains("func hello() {}"))
        XCTAssertTrue(text.contains("--- End \(name) ---"))
    }

    func testBuildAttachmentTextMixedTypes() throws {
        let tmp = NSTemporaryDirectory() + "mention-test-\(UUID().uuidString).txt"
        try "content".write(toFile: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: tmp) }

        let manager = MentionAutocompleteManager()
        manager.attachedMentions = [
            MentionAttachment(id: tmp, displayName: URL(fileURLWithPath: tmp).lastPathComponent, kind: .file),
            MentionAttachment(id: "https://example.com", displayName: "https://example.com", kind: .url)
        ]

        let text = manager.buildAttachmentText()
        XCTAssertTrue(text.contains("--- File:"), "Should contain file attachment")
        XCTAssertTrue(text.contains("[Attached URL: https://example.com]"), "Should contain URL attachment")
    }

    func testBuildAttachmentTextEmpty() {
        let manager = MentionAutocompleteManager()
        XCTAssertEqual(manager.buildAttachmentText(), "", "No attachments should produce empty string")
    }

    func testBuildAttachmentTextNonexistentFile() {
        let manager = MentionAutocompleteManager()
        manager.attachedMentions = [
            MentionAttachment(id: "/nonexistent/file.swift", displayName: "file.swift", kind: .file)
        ]
        let text = manager.buildAttachmentText()
        XCTAssertEqual(text, "", "Nonexistent file should produce empty string")
    }

    // MARK: - selectTopResult Tests

    func testSelectTopResultSelectsHighlightedIndex() {
        let manager = MentionAutocompleteManager()
        manager.results = [
            MentionResult(id: "a.swift", displayName: "a.swift", detail: "", kind: .file, score: 1, matchedIndices: []),
            MentionResult(id: "b.swift", displayName: "b.swift", detail: "", kind: .file, score: 1, matchedIndices: [])
        ]
        manager.selectedIndex = 1

        var text = "@b"
        manager.selectTopResult(inputText: &text)
        XCTAssertEqual(manager.attachedMentions.first?.id, "b.swift")
    }

    func testSelectTopResultWithEmptyResults() {
        let manager = MentionAutocompleteManager()
        manager.results = []

        var text = "@nothing"
        manager.selectTopResult(inputText: &text)
        XCTAssertTrue(manager.attachedMentions.isEmpty, "Should not add attachment when no results")
        XCTAssertEqual(text, "@nothing", "Text should be unchanged")
    }

    func testLocalPlanPageMentionInsertsMarkdownLink() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("mention-plan-link-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try MarkdownPlanStore(projectRoot: root).save(MarkdownPlanDocument(
            id: "launch-plan",
            title: "Launch Plan",
            bodyMarkdown: "# Launch Plan\n\n- [ ] Ship"
        ))

        let manager = MentionAutocompleteManager()
        manager.setProjectRoot(root.path)
        manager.checkForMention(in: "Use @#Launch")

        XCTAssertTrue(manager.isVisible)
        XCTAssertEqual(manager.results.first?.kind, .page)
        var text = "Use @#Launch"
        manager.selectTopResult(inputText: &text)
        XCTAssertEqual(text, "Use [Launch Plan](burin://plan/launch-plan) ")

        manager.checkForMention(in: "Use @[[Launch Plan")
        XCTAssertTrue(manager.isVisible)
        XCTAssertEqual(manager.results.first?.kind, .page)
        text = "Use @[[Launch Plan"
        manager.selectTopResult(inputText: &text)
        XCTAssertEqual(text, "Use [Launch Plan](burin://plan/launch-plan) ")
    }

    func testLocalPlanMentionUsesSelectedWorkspaceWithoutAnOverride() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mention-workspace-\(UUID().uuidString)", isDirectory: true)
        let previous = WorkspaceSelection.shared.projectRoot.map { Workspace(primaryPath: $0) }
        defer {
            WorkspaceSelection.shared.configure(workspace: previous)
            try? FileManager.default.removeItem(at: root)
        }
        try MarkdownPlanStore(projectRoot: root).save(MarkdownPlanDocument(
            id: "selected-workspace-plan", title: "Selected workspace plan", bodyMarkdown: "# Ship"
        ))
        WorkspaceSelection.shared.configure(workspace: Workspace(primaryPath: root.path))

        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "Use @#Selected")

        XCTAssertEqual(manager.results.first?.kind, .page)
        var text = "Use @#Selected"
        manager.selectTopResult(inputText: &text)
        XCTAssertEqual(text, "Use [Selected workspace plan](burin://plan/selected-workspace-plan) ")
    }

    // MARK: - Out-of-bounds Guards

    func testSelectResultOutOfBoundsDoesNothing() {
        let manager = MentionAutocompleteManager()
        manager.results = [
            MentionResult(id: "a", displayName: "a", detail: "", kind: .file, score: 1, matchedIndices: [])
        ]

        var text = "@a"
        manager.selectResult(at: 5, inputText: &text)
        XCTAssertTrue(manager.attachedMentions.isEmpty)

        manager.selectResult(at: -1, inputText: &text)
        XCTAssertTrue(manager.attachedMentions.isEmpty)
    }

    func testMoveSelectionWithEmptyResults() {
        let manager = MentionAutocompleteManager()
        manager.results = []
        manager.selectedIndex = 0

        manager.moveSelection(by: 1)
        XCTAssertEqual(manager.selectedIndex, 0, "Should not change with empty results")
    }

    // MARK: - State Transition Tests

    func testCheckForMentionResetsSelectedIndex() {
        let manager = MentionAutocompleteManager()
        manager.selectedIndex = 5

        manager.checkForMention(in: "Look at @Main")
        XCTAssertEqual(manager.selectedIndex, 0, "selectedIndex should reset on new query")
    }

    func testDismissOnEmptyInput() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "@something")
        XCTAssertTrue(manager.isVisible)

        manager.checkForMention(in: "")
        XCTAssertFalse(manager.isVisible, "Should dismiss when input has no @")
    }

    func testDismissWhenAtCompletedWithSpace() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "@file")
        XCTAssertTrue(manager.isVisible)

        manager.checkForMention(in: "@file.swift ")
        XCTAssertFalse(manager.isVisible, "Should dismiss when @ mention is followed by space")
    }

    // MARK: - Edge Cases

    func testJustAtSign() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "@")
        XCTAssertTrue(manager.isVisible, "Just @ should show popup")
        XCTAssertEqual(manager.query, "")
    }

    func testAtSignAtStartOfInput() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "@Main")
        XCTAssertTrue(manager.isVisible)
        XCTAssertEqual(manager.query, "Main")
    }

    func testPathMentionNonexistentDirectory() {
        let manager = MentionAutocompleteManager()
        manager.checkForMention(in: "@/nonexistent_dir_12345/")
        XCTAssertTrue(manager.isVisible)
        XCTAssertTrue(manager.results.isEmpty, "Nonexistent directory should yield no results")
    }

    // MARK: - MentionKind Tests

    func testMentionKindIcons() {
        XCTAssertEqual(MentionKind.file.icon, "doc.text")
        XCTAssertEqual(MentionKind.url.icon, "globe")
        XCTAssertEqual(MentionKind.path.icon, "folder")
    }

    // MARK: - InputSubmitMode Tests

    func testInputSubmitModeProperties() {
        XCTAssertEqual(InputSubmitMode.cmdEnterToSubmit.sendShortcut, "Cmd+Enter")
        XCTAssertEqual(InputSubmitMode.enterToSubmit.sendShortcut, "Enter")
        XCTAssertFalse(InputSubmitMode.cmdEnterToSubmit.displayName.isEmpty)
        XCTAssertFalse(InputSubmitMode.enterToSubmit.description.isEmpty)
    }

    func testInputSubmitModeRawValues() {
        XCTAssertEqual(InputSubmitMode(rawValue: "cmd_enter"), .cmdEnterToSubmit)
        XCTAssertEqual(InputSubmitMode(rawValue: "enter"), .enterToSubmit)
        XCTAssertNil(InputSubmitMode(rawValue: "invalid"))
    }

    // MARK: - Activate / Deactivate Tests

    func testActivateSetsCallbacks() {
        let manager = MentionAutocompleteManager()
        var submitCalled = false
        var newlineCalled = false
        var selectCalled = false

        manager.activate(
            onSelectResult: { selectCalled = true },
            onSubmit: { submitCalled = true },
            onInsertNewline: { newlineCalled = true }
        )

        manager.onSelectResult?()
        XCTAssertTrue(selectCalled)

        manager.onSubmit?()
        XCTAssertTrue(submitCalled)

        manager.onInsertNewline?()
        XCTAssertTrue(newlineCalled)

        manager.deactivate()
    }

    func testDefaultSubmitModeIsEnterToSend() {
        // NOTE: InputSubmitMode.current reads UserDefaults.standard internally
        // and cannot be injected. This test saves/restores the key to minimise
        // interference under parallel execution.
        let saved = UserDefaults.standard.string(forKey: "burin_inputSubmitMode")
        defer {
            if let saved {
                UserDefaults.standard.set(saved, forKey: "burin_inputSubmitMode")
            } else {
                UserDefaults.standard.removeObject(forKey: "burin_inputSubmitMode")
            }
        }
        UserDefaults.standard.removeObject(forKey: "burin_inputSubmitMode")
        let manager = MentionAutocompleteManager()
        XCTAssertEqual(manager.submitMode, .enterToSubmit)
    }
}
