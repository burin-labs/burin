import LSPClient
import XCTest
@testable import BurinApp

/// A rename once wrote to disk behind an open tab, so saving the tab undid it
/// and reloading the tab dropped the person's edits.
@MainActor
final class ProjectFileEditorTests: XCTestCase {
    private var directory: URL!
    private let documents = OpenDocuments()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("file editor \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        documents.closeAll()
        try FileManager.default.removeItem(at: directory)
    }

    func testAClosedFileIsWritten() throws {
        let path = try file("👍 old\n")
        rename(path, line: 0, from: 3)
        XCTAssertEqual(try disk(path), "👍 new\n")
    }

    func testACleanTabIsChangedAndSaved() throws {
        let path = try file("old\n")
        let document = try open(path)
        rename(path, line: 0, from: 0)
        XCTAssertEqual(document.content, "new\n")
        XCTAssertFalse(document.hasUnsavedChanges)
        XCTAssertEqual(try disk(path), "new\n")
    }

    func testATabWithUnsavedEditsKeepsThemAndStaysUnsaved() throws {
        let path = try file("old\n")
        let document = try open(path)
        document.change(to: "typed\nold\n", basedOn: document.content)
        rename(path, line: 1, from: 0)
        XCTAssertEqual(document.content, "typed\nnew\n")
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertNil(document.conflict)
        XCTAssertEqual(try disk(path), "old\n")
    }

    func testACleanTabWhoseFileChangedOnDiskOverwritesNothing() throws {
        let path = try file("old\n")
        let document = try open(path)
        try "from elsewhere\n".write(toFile: path, atomically: true, encoding: .utf8)
        rename(path, line: 0, from: 0)
        XCTAssertEqual(document.content, "new\n")
        XCTAssertEqual(document.conflict?.diskContent, "from elsewhere\n")
        XCTAssertEqual(try disk(path), "from elsewhere\n")
    }

    func testAClosedFileThatChangesWhileItIsEditedIsLeftAlone() throws {
        let path = try file("old\n")
        XCTAssertThrowsError(try ProjectFileEditor.change(path) { _ in
            try "from elsewhere\n".write(toFile: path, atomically: true, encoding: .utf8)
            return "new\n"
        })
        XCTAssertEqual(try disk(path), "from elsewhere\n")
    }

    func testAClosedFileIsWrittenThroughItsLink() throws {
        let path = try file("old\n")
        let link = path + "-link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
        rename(link, line: 0, from: 0)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), path)
        XCTAssertEqual(try disk(path), "new\n")
    }

    /// A rename can reach many files, and must not ask about each of them.
    func testAReadOnlyTabIsChangedButNotSavedAndNothingIsAsked() throws {
        let mayReplace = DocumentModel.mayReplaceReadOnly
        defer { DocumentModel.mayReplaceReadOnly = mayReplace }
        DocumentModel.mayReplaceReadOnly = { _ in XCTFail("asked"); return true }
        let path = try file("old\n")
        let document = try open(path)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
        rename(path, line: 0, from: 0)
        XCTAssertEqual(document.content, "new\n")
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertEqual(try disk(path), "old\n")
    }

    /// An agent's change used to replace the tab's text, unsaved edits and all.
    func testAFileAnAgentChangedNeverReplacesUnsavedEdits() throws {
        let path = try file("old\n")
        let document = try open(path)
        document.change(to: "typed\n", basedOn: document.content)
        try "agent\n".write(toFile: path, atomically: true, encoding: .utf8)
        document.readDiskChange()
        XCTAssertEqual(document.content, "typed\n")
        XCTAssertEqual(document.conflict?.diskContent, "agent\n")

        document.resolveConflict(.reloadFromDisk)
        try "agent again\n".write(toFile: path, atomically: true, encoding: .utf8)
        document.readDiskChange()
        XCTAssertEqual(document.content, "agent again\n")
        XCTAssertFalse(document.hasUnsavedChanges)
    }

    func testReplaceInProjectChangesTheOpenTextWhereverItHasMoved() async throws {
        let path = try file("old\n")
        let document = try open(path)
        document.change(to: "typed old\n\nold\n", basedOn: document.content)
        let search = try await searchForOld()
        XCTAssertEqual(search.resultCount, 1)
        search.replaceAll()
        XCTAssertEqual(document.content, "typed new\n\nnew\n")
        XCTAssertEqual(try disk(path), "old\n")
        let notice = NotificationManager.shared.notifications.map { "\($0)" }.joined()
        XCTAssertTrue(notice.contains("on 2 lines. The results listed 1"), notice)
    }

    func testReplaceInProjectNamesTheFilesItCouldNotWrite() async throws {
        let locked = directory.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let path = locked.appendingPathComponent("\(UUID().uuidString).txt").path
        try "old\n".write(toFile: path, atomically: true, encoding: .utf8)
        let writable = try file("old\n")
        let search = try await searchForOld()
        XCTAssertEqual(search.resultCount, 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        let shown = Set(NotificationManager.shared.notifications.map(\.id))
        search.replaceAll()
        XCTAssertEqual(try disk(path), "old\n")
        XCTAssertEqual(try disk(writable), "new\n")
        let notice = NotificationManager.shared.notifications.filter { !shown.contains($0.id) }.map { "\($0)" }.joined()
        XCTAssertTrue(notice.contains(URL(fileURLWithPath: path).lastPathComponent), notice)
        XCTAssertFalse(notice.contains("since the search"), notice)
    }

    /// The server's positions are for the text it had when it was asked.
    func testSkipsAndNamesFilesChangedAfterTheServerWasAsked() throws {
        let closed = try file("old\n")
        let tab = try file("old\n")
        let untouched = try file("old\n")
        let document = try open(tab)
        Thread.sleep(forTimeInterval: 0.02)
        let requestedAt = Date()
        Thread.sleep(forTimeInterval: 0.02)
        try "a line\nold\n".write(toFile: closed, atomically: true, encoding: .utf8)
        document.change(to: "typed\nold\n", basedOn: document.content)
        let range = LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 3))
        ProjectFileEditor.apply(LSPWorkspaceEdit(
            changes: Dictionary(uniqueKeysWithValues: [closed, tab, untouched].map {
                (LSPFileURI.uri(forPath: $0), [LSPTextEdit(range: range, newText: "new")])
            }),
            requestedAt: requestedAt
        ))
        XCTAssertEqual(try disk(closed), "a line\nold\n")
        XCTAssertEqual(document.content, "typed\nold\n")
        XCTAssertEqual(try disk(untouched), "new\n")
        let notice = NotificationManager.shared.notifications.map { "\($0)" }.joined()
        for path in [closed, tab] { XCTAssertTrue(notice.contains(URL(fileURLWithPath: path).lastPathComponent), notice) }
        XCTAssertFalse(notice.contains(URL(fileURLWithPath: untouched).lastPathComponent), notice)
    }

    private func searchForOld() async throws -> ProjectSearchModel {
        let search = ProjectSearchModel()
        search.projectRoot = directory.path
        search.query = "old"
        search.replaceText = "new"
        search.search()
        for _ in 0..<200 where search.isSearching { try await Task.sleep(for: .milliseconds(25)) }
        return search
    }

    private func rename(_ path: String, line: Int, from character: Int) {
        let range = LSPRange(start: LSPPosition(line: line, character: character),
                             end: LSPPosition(line: line, character: character + 3))
        ProjectFileEditor.apply(LSPWorkspaceEdit(changes: [
            LSPFileURI.uri(forPath: path): [LSPTextEdit(range: range, newText: "new")]
        ]))
    }

    private func file(_ text: String) throws -> String {
        let path = directory.appendingPathComponent("\(UUID().uuidString).txt").path
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func open(_ path: String) throws -> DocumentModel { try documents.open(path) }

    private func disk(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }
}
