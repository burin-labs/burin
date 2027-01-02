import Observation
import XCTest
@testable import BurinApp

@MainActor
final class OpenDocumentLifetimeTests: XCTestCase {
    private var window: MountedEditorWindow!
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("OpenDocuments-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt"] {
            try name.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    override func tearDown() async throws {
        window?.close()
        window = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }

    func testTheFirstFileOpenedIsFreedWithItsTab() throws {
        window = try MountedEditorWindow(files: ["first.txt": "first\n", "second.txt": "second\n"], opensProject: false)
        window.settle(1)
        weak var closed: DocumentModel?
        autoreleasepool {
            window.open("first.txt")
            closed = OpenDocuments.document(at: window.path("first.txt"))
        }
        XCTAssertNotNil(closed)
        window.open("second.txt")
        window.open("first.txt")
        NotificationCenter.default.post(name: .closeTab, object: nil)
        window.wait(10) { closed == nil }
        XCTAssertNil(OpenDocuments.document(at: window.path("first.txt")), "the tab never closed")
        XCTAssertNil(closed, "the document outlives its tab")
    }

    func testEveryWindowsDocumentsAreFoundAndAFileIsOneDocument() throws {
        let (first, second) = (OpenDocuments(), OpenDocuments())
        let document = try first.open(path("a.txt"))
        document.change(to: "unsaved", basedOn: document.content)
        try second.open(path("b.txt"))

        XCTAssertTrue(UnsavedChangesManager.shared.unsavedDocuments.contains { $0.doc === document })
        XCTAssertTrue(OpenDocuments.document(at: path("a.txt")) === document)
        let resolved = try XCTUnwrap(realpath(path("a.txt"), nil))
        defer { free(resolved) }
        XCTAssertNotEqual(String(cString: resolved), path("a.txt"), "the folder has no link to resolve")
        XCTAssertTrue(OpenDocuments.document(at: String(cString: resolved)) === document)

        XCTAssertTrue(try second.open(path("a.txt")) === document)
        first.close(path("a.txt"))
        XCTAssertNil(first[path("a.txt")])
        XCTAssertTrue(OpenDocuments.document(at: path("a.txt")) === document, "the other window still shows it")
        second.closeAll()
        XCTAssertNil(OpenDocuments.document(at: path("a.txt")))
    }

    func testUnsavedEditsOutliveTheirWindowAndSavedFilesDoNot() throws {
        weak var saved: DocumentModel?
        try autoreleasepool {
            let closing = OpenDocuments()
            try closing.open(path("a.txt")).change(to: "unsaved", basedOn: "a.txt")
            saved = try closing.open(path("b.txt"))
        }
        XCTAssertEqual(OpenDocuments.document(at: path("a.txt"))?.content, "unsaved", "quitting must still ask about it")
        XCTAssertNil(saved)

        let next = OpenDocuments()
        XCTAssertEqual(try next.open(path("a.txt")).content, "unsaved")
        next.closeAll()
        XCTAssertNil(OpenDocuments.document(at: path("a.txt")))
    }

    func testAClosedWindowsFilesAreNoLongerOpen() throws {
        window = try MountedEditorWindow(files: ["saved.txt": "saved\n", "edited.txt": "edited\n"], opensProject: false)
        window.settle(1)
        window.open("saved.txt")
        window.open("edited.txt")
        let documents = window.services.documents
        let (saved, edited) = (window.path("saved.txt"), window.path("edited.txt"))
        documents.all[edited]?.change(to: "unsaved", basedOn: "edited\n")
        XCTAssertNotNil(OpenDocuments.document(at: saved))
        window.closeKeepingFiles()
        XCTAssertNil(OpenDocuments.document(at: saved))
        XCTAssertNotNil(OpenDocuments.document(at: edited))
        documents.all[edited]?.discardEdits()
        documents.closeAll()
    }

    func testAViewFollowsOnlyThePathItReads() throws {
        let documents = OpenDocuments()
        let redrawn = expectation(description: "the view that reads the path redraws")
        let other = expectation(description: "a view that reads another path does not")
        other.isInverted = true
        withObservationTracking { _ = documents[path("a.txt")] } onChange: { redrawn.fulfill() }
        withObservationTracking { _ = documents[path("c.txt")] } onChange: { other.fulfill() }
        try documents.open(path("a.txt"))
        wait(for: [redrawn, other], timeout: 0.2)
        documents.closeAll()
    }
}
