import Foundation
import Combine
import XCTest
@testable import BurinApp

@MainActor
final class IDEEditingIntegrationTests: XCTestCase {
    func testKeepingLocalEditsRemainsRecoverableAfterRestoringOriginalText() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("main.swift")
        let original = "local\n"
        let disk = "incoming\n"
        try original.write(to: file, atomically: true, encoding: .utf8)
        let document = DocumentModel(filePath: file.path)
        defer { document.stopWatching() }
        document.change(to: "unsaved local edits", basedOn: document.content)
        try disk.write(to: file, atomically: true, encoding: .utf8)
        document.conflict = FileConflict(filePath: file.path, localContent: document.content,
                                         diskContent: disk, timestamp: Date())
        document.resolveConflict(.keepLocal)
        XCTAssertEqual(document.content, "unsaved local edits")
        document.change(to: original, basedOn: document.content)
        XCTAssertTrue(document.hasUnsavedChanges)
        let recovery = UnsavedChangesManager.shared
        let previousRoot = recovery.projectRoot
        let previousDocuments = recovery.openDocuments
        recovery.projectRoot = directory.path
        recovery.openDocuments = [file.path: document]
        defer {
            recovery.clearCache()
            recovery.openDocuments = previousDocuments
            recovery.projectRoot = previousRoot
        }
        recovery.cacheUnsavedContent()
        XCTAssertEqual(recovery.restoreCachedContent(for: file.path), document.content)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), disk)
        await document.save()
        XCTAssertFalse(document.hasUnsavedChanges)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)
    }

    func testProjectReplaceDoesNotSearchInsertedText() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("main.swift")
        let search = ProjectSearchModel()
        search.projectRoot = directory.path
        for (regex, word, query, replacement, source, expected) in [
            (false, false, "needle", "needle_plus", "needle needle\n", "needle_plus needle_plus\n"),
            (false, true, "needle", "$1", "needle needles\n", "$1 needles\n"),
            (true, false, "(needle)", "$1_plus", "needle needle\n", "needle_plus needle_plus\n")
        ] {
            try source.write(to: file, atomically: true, encoding: .utf8)
            search.query = query
            search.replaceText = replacement
            search.useRegex = regex
            search.wholeWord = word
            let ready = expectation(description: "project search completed")
            let subscription = search.$isSearching.dropFirst().filter { !$0 }.sink { _ in ready.fulfill() }
            search.search()
            await fulfillment(of: [ready], timeout: 5)
            subscription.cancel()
            XCTAssertEqual(search.resultCount, 1)
            search.replaceAll()
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), expected)
        }
    }

    func testProjectSearchUsesGitEligibilityAndCompleteReplacementResults() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", directory.path, "init", "--quiet"]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        try "ignored.txt\n".write(to: directory.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "ignored-only".write(to: directory.appendingPathComponent("ignored.txt"), atomically: true, encoding: .utf8)
        let file = directory.appendingPathComponent("untracked:fixture.swift")
        let search = ProjectSearchModel()
        search.projectRoot = directory.path
        func find(_ query: String) async {
            search.query = query
            let ready = expectation(description: "search completed")
            let subscription = search.$isSearching.dropFirst().filter { !$0 }.sink { _ in ready.fulfill() }
            search.search()
            await fulfillment(of: [ready], timeout: 5)
            subscription.cancel()
        }
        await find("ignored-only")
        XCTAssertEqual(search.resultCount, 0)
        try String(repeating: "value12\n", count: 260).write(to: file, atomically: true, encoding: .utf8)
        search.useRegex = true
        await find("(\\d+)")
        XCTAssertEqual(search.resultCount, 260)
        XCTAssertFalse(search.isTruncated)
        XCTAssertTrue(search.canReplaceAll)
        XCTAssertEqual(search.results.first?.relativePath, file.lastPathComponent)
        let first = try XCTUnwrap(search.results.first)
        XCTAssertEqual((first.lineContent as NSString).substring(with: try XCTUnwrap(first.matchRange)), "12")
        search.query = "pending"
        XCTAssertFalse(search.canReplaceAll)
        search.query = "(\\d+)"
        search.replaceText = "[$1]"
        search.replaceAll()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), String(repeating: "value[12]\n", count: 260))
        try String(repeating: "value12\n", count: 501).write(to: file, atomically: true, encoding: .utf8)
        await find("(\\d+)")
        XCTAssertEqual(search.resultCount, 500)
        XCTAssertTrue(search.isTruncated)
        XCTAssertFalse(search.canReplaceAll)
        search.replaceAll()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), String(repeating: "value12\n", count: 501))
    }

    func testUnreadableReloadKeepsEditsAndCannotOverwriteDisk() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try "original".write(to: file, atomically: true, encoding: .utf8)
        let document = DocumentModel(filePath: file.path)
        defer { document.stopWatching() }
        document.stopWatching()
        document.change(to: "local edits", basedOn: document.content)
        let unreadable = Data([0xFF])
        try unreadable.write(to: file)
        await document.loadFile()
        await document.save()
        XCTAssertEqual(document.content, "local edits")
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertNotNil(document.lastError)
        XCTAssertEqual(try Data(contentsOf: file), unreadable)
        try "recovered".write(to: file, atomically: true, encoding: .utf8)
        await document.loadFile()
        document.change(to: "saved after recovery", basedOn: document.content)
        await document.save()
        XCTAssertFalse(document.hasUnsavedChanges)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), document.content)
    }
}
