import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class DispatcherUITests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DispatcherUITests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: tempRoot.appendingPathComponent(".burin").appendingPathComponent("conversations"),
            withIntermediateDirectories: true
        )
        await ChatHistoryService.shared.configure(projectRoot: tempRoot.path)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try await super.tearDown()
    }

    func testSessionDrawerRendersSavedDispatcherSummaries() throws {
        let first = ChatHistoryService.shared.createConversation(title: "Fix parser state")
        ChatHistoryService.shared.updateDispatcherSummary(
            id: first,
            summary: "Summarized dispatcher state for parser routing."
        )
        _ = ChatHistoryService.shared.createConversation(title: "Website launch")

        let sut = SessionDrawer(
            chatHistory: ChatHistoryService.shared,
            onSelect: { _ in },
            onNew: {},
            onDelete: { _ in },
            onClose: {}
        )
        let view = try sut.inspect()
        let texts = view.findAll(ViewType.Text.self).compactMap { try? $0.string() }
        let images = view.findAll(ViewType.Image.self).compactMap { try? $0.actualImage().name() }

        XCTAssertTrue(texts.contains("Summarized dispatcher state for parser routing."))
        XCTAssertEqual(view.findAll(ViewType.TextField.self).count, 2)
        XCTAssertTrue(images.contains("rectangle.stack"))
        XCTAssertTrue(images.contains("plus"))
        XCTAssertTrue(images.contains("trash"))
    }
}
