import Foundation
import XCTest

final class ApprovalResolverTopologyTests: XCTestCase {
    func testSharedResolverWrapsAgentFirstAndDefaultSurfaces() throws {
        let source = try sourceFile("Sources/BurinApp/Views/Editor/Shell/EditorView+Subviews.swift")
        let container = try section(
            in: source,
            after: "private var editorModeContainer: some View {",
            before: "@ViewBuilder\n    private var editorModeContent: some View {"
        )
        let branches = try section(
            in: source,
            after: "private var editorModeContent: some View {",
            before: "private var nonAgentModeContent: some View {"
        )

        XCTAssertTrue(
            container.contains(".approvalSheet(observer: conversation.approvalObserver)"),
            "The shared editor shell must own the primary conversation's approval resolver"
        )
        XCTAssertTrue(branches.contains("agentModeContent"), "Agent-first must remain under the shared resolver")
        XCTAssertTrue(branches.contains("nonAgentModeContent"), "The default surface must remain under the shared resolver")
    }

    func testPanelResolverIsReservedForNonPrimaryPanes() throws {
        let source = try sourceFile("Sources/BurinApp/Views/Conversation/LLMPanelView.swift")

        XCTAssertTrue(
            source.contains(".approvalSheet(observer: approvalObserver, isEnabled: paneID != nil)"),
            "Primary panels defer to the shared shell; non-primary panes resolve their own conversation"
        )
    }

    func testDisabledResolverCannotClearTheSharedQueue() throws {
        let source = try sourceFile("Sources/BurinApp/Views/Overlays/ApprovalSheetView.swift")

        XCTAssertTrue(
            source.contains("guard isEnabled, !isPresented, !observer.pending.isEmpty else { return }"),
            "A disabled inner resolver must not deny work owned by the shared shell"
        )
    }

    private func sourceFile(_ path: String) throws -> String {
        try String(contentsOf: repositoryRoot.appendingPathComponent(path), encoding: .utf8)
    }

    private var repositoryRoot: URL {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while directory.path != "/" {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
                return directory
            }
            directory.deleteLastPathComponent()
        }
        XCTFail("Could not locate repository root from \(#filePath)")
        return URL(fileURLWithPath: "/")
    }

    private func section(in source: String, after start: String, before end: String) throws -> Substring {
        let startRange = try XCTUnwrap(source.range(of: start))
        let endRange = try XCTUnwrap(source.range(of: end, range: startRange.upperBound..<source.endIndex))
        return source[startRange.upperBound..<endRange.lowerBound]
    }
}
