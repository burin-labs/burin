import AcceptanceSupport
import AppKit
import XCTest
@testable import BurinApp

/// An edit by the assistant takes a while. It replaces the code it was made
/// from, and nothing else.
@MainActor
final class InlineEditPlaceTests: XCTestCase {
    private static let text = "one\ntwo\nthree\n"
    private var url: URL!
    private var documents: OpenDocuments!
    private var document: DocumentModel!
    private var service: InlineEditService!
    private var pane: PaneID!
    private var answer = ""

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("inline-edit-\(UUID().uuidString).swift")
        try Self.text.write(to: url, atomically: true, encoding: .utf8)
        documents = OpenDocuments()
        document = try documents.open(url.path)
        let split = EditorSplitState()
        pane = split.focusedPane
        service = InlineEditService(documents: documents, split: split) { [unowned self] _, _ in answer }
    }

    override func tearDown() async throws {
        document.discardEdits()
        documents.closeAll()
        try? FileManager.default.removeItem(at: url)
    }

    func testAnEditReplacesItsCodeAndUndoBringsItBackInOneStep() async throws {
        let editor = Editor(document)
        try await offer("zwei\nzweieinhalb", for: "two")
        XCTAssertEqual(try accept(), [])
        XCTAssertEqual(document.content, "one\nzwei\nzweieinhalb\nthree\n")
        XCTAssertEqual(editor.view.string, document.content)
        XCTAssertNil(service.state(in: pane, of: document))

        document.undoManager.undo()
        XCTAssertEqual(document.content, Self.text)
        XCTAssertFalse(document.undoManager.canUndo)
    }

    func testAnEditFindsItsCodeWhenTextWasTypedAbove() async throws {
        let editor = Editor(document)
        try await offer("zwei", for: "two")
        editor.view.setSelectedRange(NSRange(location: 0, length: 0))
        editor.view.insertText("zero ", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(try accept(), [])
        XCTAssertEqual(document.content, "zero one\nzwei\nthree\n")
    }

    func testAnEditChangesNothingWhenItsCodeIsGone() async throws {
        let editor = Editor(document)
        try await offer("drei", for: "three")
        document.change(to: "one\n", basedOn: document.content)
        XCTAssertEqual(editor.view.string, "one\n")
        XCTAssertEqual(
            try accept(), ["The code in \(url.lastPathComponent) changed while Burin was working. Nothing was replaced."]
        )
        XCTAssertEqual(document.content, "one\n")
        XCTAssertEqual(try ready().editedCode, "drei", "it can still be copied")
    }

    /// As in two panes or two windows.
    func testAFileInTwoEditorsTakesAnEditOnce() async throws {
        let editors = [Editor(document), Editor(document)]
        try await offer("two two", for: "two")
        XCTAssertEqual(try accept(), [])
        XCTAssertEqual(document.content, "one\ntwo two\nthree\n")
        XCTAssertEqual(editors.map(\.view.string), [document.content, document.content])
        document.undoManager.undo()
        XCTAssertEqual(document.content, Self.text)
    }

    private func offer(_ edited: String, for code: String) async throws {
        answer = edited
        let range = (document.content as NSString).range(of: code)
        service.request(.init(instruction: "", code: code, range: range), in: pane, of: document)
        await TestWait.until("the answer") { service.state(in: pane, of: document) != .writing }
        XCTAssertEqual(try ready().editedCode, edited)
    }

    private func ready() throws -> InlineEditService.Result {
        guard case .ready(let result) = service.state(in: pane, of: document) else { throw CocoaError(.featureUnsupported) }
        return result
    }

    /// What the person is told.
    private func accept() throws -> [String] {
        let before = Set(NotificationManager.shared.notifications.map(\.id))
        service.accept(try ready(), in: pane, of: document)
        return NotificationManager.shared.notifications.filter { !before.contains($0.id) }.map(\.message)
    }

    @MainActor
    private final class Editor {
        let view = NativeEditorTextView(usingTextLayoutManager: false)
        private let coordinator = NativeCodeEditorView.Coordinator(text: .constant(""), gutterData: GutterData())

        init(_ document: DocumentModel) {
            view.isRichText = false
            view.string = document.content
            view.editorCoordinator = coordinator
            view.delegate = coordinator
            coordinator.textView = view
            coordinator.filePath = document.filePath
            coordinator.documentText = document.content
            coordinator.document = document
        }
    }
}
