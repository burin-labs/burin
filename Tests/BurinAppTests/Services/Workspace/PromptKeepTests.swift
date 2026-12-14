//
//  PromptKeepTests.swift
//  BurinAppTests
//
//  Keep: staged prompt edits written to their files, and the files Keep refuses.
//

import AppKit
import XCTest
@testable import BurinApp

@MainActor
final class PromptKeepTests: XCTestCase {
    /// Edits stay staged in memory; Keep writes them through the multibuffer
    /// writer, and refuses when the file no longer holds the recorded text.
    func testStagedEditIsWrittenOnlyByKeepAndConflictsWhenTheFileChanged() async throws {
        let root = try makeScratchRoot()
        let template = root.appendingPathComponent("system.harn.prompt")
        let source = "You are {{ persona }}.\n{{ if strict }}\nFollow every rule exactly.\n{{ end }}\n"
        try source.write(to: template, atomically: true, encoding: .utf8)

        var changeSet = PromptChangeSet()
        changeSet.stage(.init(
            templatePath: template.path, templateURI: template.path, renderID: "r1", outputStart: 25,
            original: "Follow every rule exactly.", replacement: "Follow every rule."
        ))
        XCTAssertEqual(try String(contentsOf: template, encoding: .utf8), source, "staging never writes")

        let plan = PromptKeepPlan.plan(changeSet, keepableRoots: [root.path])
        XCTAssertEqual(plan.conflicts, [])
        XCTAssertEqual(plan.changes.first?.lineRange, 3...3)
        // Keep through the store, as the menu does: the edits clear and the text reloads as recorded.
        let store = TestbenchReplayStore()
        store.configure(projectRoot: root.path)
        store.changeSet = changeSet
        let generation = store.changeSetGeneration
        await store.keepEdits().value
        XCTAssertTrue(store.changeSet.isEmpty, store.sourceStatus ?? "")
        XCTAssertEqual(store.changeSetGeneration, generation + 1)
        XCTAssertEqual(
            try String(contentsOf: template, encoding: .utf8),
            "You are {{ persona }}.\n{{ if strict }}\nFollow every rule.\n{{ end }}\n"
        )

        // The file now lacks the recorded text, so keeping again is a conflict, not a guess.
        let again = PromptKeepPlan.plan(changeSet, keepableRoots: [root.path])
        XCTAssertEqual(again.changes, [])
        XCTAssertEqual(again.conflicts.count, 1)
        XCTAssertTrue(again.conflicts[0].contains("changed on disk since the run"))

        // Staging the recorded text again drops the edit.
        changeSet.stage(.init(
            templatePath: template.path, templateURI: template.path, renderID: "r1", outputStart: 25,
            original: "Follow every rule exactly.", replacement: "Follow every rule exactly."
        ))
        XCTAssertTrue(changeSet.isEmpty)
    }

    /// Deleting or inserting whole lines leaves one side of the changed window
    /// empty; Keep must not write that empty side back as a blank line.
    func testKeepDeletesAndInsertsWholeLinesWithoutLeavingABlankLine() async throws {
        let root = try makeScratchRoot()
        struct Case { let source, original, replacement, kept: String }
        let cases = [
            Case(source: "a\nb\nc", original: "b\n", replacement: "", kept: "a\nc"),
            Case(source: "a\nb\nc\n", original: "c\n", replacement: "", kept: "a\nb\n"),
            Case(source: "a\nb", original: "\nb", replacement: "", kept: "a"),
            Case(source: "a\nb\nc", original: "a\n", replacement: "", kept: "b\nc"),
            Case(source: "a\nc", original: "a\n", replacement: "a\nb\n", kept: "a\nb\nc"),
            Case(source: "a\nb", original: "b", replacement: "b\nc", kept: "a\nb\nc")
        ]
        for (offset, item) in cases.enumerated() {
            let template = root.appendingPathComponent("t\(offset).harn.prompt")
            try item.source.write(to: template, atomically: true, encoding: .utf8)
            var changeSet = PromptChangeSet()
            changeSet.stage(.init(
                templatePath: template.path, templateURI: template.path, renderID: "r", outputStart: 0,
                original: item.original, replacement: item.replacement
            ))
            let saved = await MultibufferDocument.keep(PromptKeepPlan.plan(changeSet, keepableRoots: [root.path]))
            XCTAssertEqual(saved.errors, [], "case \(offset)")
            XCTAssertEqual(saved.savedPaths, [template.path])
            XCTAssertEqual(try String(contentsOf: template, encoding: .utf8), item.kept, "case \(offset)")
        }
    }

    func testKeepResolvesAllEditsAgainstTheOriginalSource() async throws {
        let root = try makeScratchRoot()
        let template = root.appendingPathComponent("system.harn.prompt")
        try "alpha\nbeta".write(to: template, atomically: true, encoding: .utf8)
        var changeSet = PromptChangeSet()
        for (offset, original, replacement) in [(0, "alpha", "beta"), (6, "beta", "gamma")] {
            changeSet.stage(.init(templatePath: template.path, templateURI: template.path, renderID: "r",
                                  outputStart: offset, original: original, replacement: replacement))
        }
        let plan = PromptKeepPlan.plan(changeSet, keepableRoots: [root.path])
        XCTAssertTrue(plan.conflicts.isEmpty)
        let saved = await MultibufferDocument.keep(plan)
        XCTAssertTrue(saved.errors.isEmpty)
        XCTAssertEqual(try String(contentsOf: template, encoding: .utf8), "beta\ngamma")
    }

    /// A run's built-in prompts are read from Burin's runtime package cache,
    /// which the next launch replaces and every project shares. Keep must never
    /// write there, even when the open folder contains that cache, and it
    /// offers the edited text to copy instead.
    func testKeepNeverWritesUnderRuntimePackages() async throws {
        let home = try makeScratchRoot()
        let cached = home.appendingPathComponent(".burin/runtime-packages/0123abcd/pipelines/partials/grounding.harn.prompt")
        try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        let builtIn = "Ground every claim.\nCite the file.\n"
        try builtIn.write(to: cached, atomically: true, encoding: .utf8)
        let own = home.appendingPathComponent("prompts/review.harn.prompt")
        try FileManager.default.createDirectory(at: own.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "Review the diff.\n".write(to: own, atomically: true, encoding: .utf8)

        func edit(_ file: URL, _ original: String, _ replacement: String) -> PromptChangeSet {
            var changeSet = PromptChangeSet()
            changeSet.stage(.init(templatePath: file.path, templateURI: file.path, renderID: "r", outputStart: 0,
                                  original: original, replacement: replacement))
            return changeSet
        }
        let store = TestbenchReplayStore()
        store.configure(projectRoot: home.path)

        let builtInEdit = edit(cached, "Cite the file.", "Run go vet and report its exit code.")
        XCTAssertTrue(store.editsBuiltInPrompts(builtInEdit))
        store.changeSet = builtInEdit
        await store.keepEdits().value
        XCTAssertEqual(try String(contentsOf: cached, encoding: .utf8), builtIn, "Keep wrote into the runtime package cache")
        XCTAssertEqual(store.changeSet, builtInEdit, "a refused Keep leaves the edits staged")
        XCTAssertTrue(store.sourceStatus?.contains("grounding.harn.prompt is a built-in prompt") == true, store.sourceStatus ?? "")

        // Copy offers the edited text, also after a Harn update replaced the
        // built-in copy so the recorded text is gone from it.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("burin-prompt-keep-\(UUID().uuidString)"))
        addTeardownBlock { pasteboard.releaseGlobally() }
        store.pasteboard = pasteboard
        try "Ground every claim.\nCite the source file and line.\n".write(to: cached, atomically: true, encoding: .utf8)
        let stale = PromptKeepPlan.plan(builtInEdit, keepableRoots: store.keepableRoots)
        XCTAssertEqual(stale.changes, [], "the file no longer holds the recorded text, so nothing can be planned from it")
        store.copyEditedText(builtInEdit)
        XCTAssertEqual(pasteboard.string(forType: .string), "grounding.harn.prompt:\nRun go vet and report its exit code.")
        XCTAssertTrue(store.sourceStatus?.hasPrefix("Copied the edited text.") == true, store.sourceStatus ?? "")

        // The project's own prompt is still kept.
        let ownEdit = edit(own, "Review the diff.", "Review the diff line by line.")
        XCTAssertFalse(store.editsBuiltInPrompts(ownEdit))
        await store.keepEdits(ownEdit).value
        XCTAssertEqual(try String(contentsOf: own, encoding: .utf8), "Review the diff line by line.\n", store.sourceStatus ?? "")
    }

    func testKeepRefusesOverlappingEditsAndPreservesNewStagedChanges() {
        var changeSet = PromptChangeSet()
        let edit = PromptChangeSet.Edit(templatePath: "/prompt", templateURI: "/prompt", renderID: "r",
                                        outputStart: 0, original: "alpha beta", replacement: "new words")
        changeSet.stage(edit)
        let snapshot = changeSet
        var newer = edit
        newer.replacement = "newer words"
        changeSet.stage(newer)
        changeSet.removeKept(snapshot, paths: ["/prompt"])
        XCTAssertEqual(changeSet.edit(renderID: "r", outputStart: 0), newer)
        changeSet.stage(.init(templatePath: "/prompt", templateURI: "/prompt", renderID: "r",
                              outputStart: 6, original: "beta", replacement: "gamma"))
        let plan = PromptKeepPlan.plan(changeSet, keepableRoots: ["/"], read: { _ in "alpha beta" })
        XCTAssertTrue(plan.changes.isEmpty)
        XCTAssertEqual(plan.conflicts.count, 1)
        XCTAssertTrue(plan.conflicts[0].contains("overlap"))
    }

    private func makeScratchRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-prompt-keep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
