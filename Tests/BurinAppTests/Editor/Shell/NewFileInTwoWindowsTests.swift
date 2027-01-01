import XCTest
@testable import BurinApp

@MainActor
final class NewFileInTwoWindowsTests: XCTestCase {
    /// A name taken in one window is taken in the other, or New File would show
    /// the first window's draft in both.
    func testANewFileInEachWindowIsItsOwn() throws {
        let first = try MountedEditorWindow(files: ["shared.txt": "text"])
        let second = try MountedEditorWindow(beside: first)
        let windows = [first, second]
        defer {
            for window in windows.reversed() {
                window.services.documents.closeAll()
                window.close()
            }
        }
        for window in windows { window.settle(1) }
        func drafts() -> [[DocumentModel]] {
            windows.map { $0.services.documents.all.values.filter(\.isUntitledDraft) }
        }
        for window in windows {
            window.bringToFront()
            NotificationCenter.default.post(name: .newFile, object: nil)
        }
        XCTAssertTrue(second.wait { drafts().allSatisfy { !$0.isEmpty } })
        XCTAssertEqual(drafts().map(\.count), [1, 1])
        XCTAssertFalse(drafts()[0].first === drafts()[1].first)
    }
}
