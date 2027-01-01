@testable import BurinApp
import XCTest

/// Saving a document whose path is a link, or whose file is read-only.
@MainActor
final class SavingThroughLinksTests: XCTestCase {
    private var folder = ""
    private var asked: [String] = []
    private var answer = false
    private let ask = DocumentModel.mayReplaceReadOnly

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("links-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try "old\n".write(toFile: folder + "/AGENTS.md", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: folder + "/CLAUDE.md", withDestinationPath: "AGENTS.md")
        DocumentModel.mayReplaceReadOnly = { [unowned self] name in
            asked.append(name)
            return answer
        }
    }

    override func tearDown() async throws {
        DocumentModel.mayReplaceReadOnly = ask
        try? FileManager.default.removeItem(atPath: folder)
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOfFile: folder + "/" + name, encoding: .utf8)
    }

    private func edit(_ name: String, to text: String) -> DocumentModel {
        let document = DocumentModel(filePath: folder + "/" + name)
        document.change(to: text, basedOn: document.content)
        return document
    }

    func testSavingALinkedFileKeepsTheLinkAndIsNotTakenForSomeoneElsesChange() async throws {
        let link = edit("CLAUDE.md", to: "new\n")
        let real = DocumentModel(filePath: folder + "/AGENTS.md")
        let saved = await link.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folder + "/CLAUDE.md"), "AGENTS.md")
        XCTAssertEqual(try read("AGENTS.md"), "new\n")

        // Whoever has the real file open hears of it, and the one that saved
        // stays as it is while the person types on.
        link.change(to: "new\nand more\n", basedOn: link.content)
        let end = Date.now.addingTimeInterval(20)
        while real.content != "new\n", .now < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(real.content, "new\n")
        XCTAssertNil(link.conflict)
        XCTAssertEqual(link.content, "new\nand more\n")
        XCTAssertTrue(link.saveNow())
        XCTAssertEqual(try read("AGENTS.md"), "new\nand more\n")

        // A change to the real file reaches the document that has the link.
        try "theirs\n".write(toFile: folder + "/AGENTS.md", atomically: true, encoding: .utf8)
        let later = Date.now.addingTimeInterval(20)
        while link.content != "theirs\n", .now < later { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(link.content, "theirs\n")
    }

    func testAReadOnlyFileIsAskedAboutOnce() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: folder + "/AGENTS.md")
        let document = edit("AGENTS.md", to: "new\n")
        XCTAssertFalse(document.saveNow())
        XCTAssertTrue(document.hasUnsavedChanges)
        XCTAssertEqual(try read("AGENTS.md"), "old\n")

        answer = true
        XCTAssertTrue(document.saveNow())
        document.change(to: "newer\n", basedOn: document.content)
        XCTAssertTrue(document.saveNow())
        XCTAssertEqual(asked, ["AGENTS.md", "AGENTS.md"], "one refusal, one agreement")
        XCTAssertEqual(try read("AGENTS.md"), "newer\n")
        let permissions = try FileManager.default.attributesOfItem(atPath: folder + "/AGENTS.md")[.posixPermissions]
        XCTAssertEqual(permissions as? Int, 0o444)
    }
}
