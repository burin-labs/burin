import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class NavigationHistoryInvalidationTests: XCTestCase {
    func testHistoryPushDoesNotRecomputeItsOwningEditorView() {
        let history = NavigationHistory()
        let bodyCounter = EditorBodyCounter()
        let host = NSHostingController(
            rootView: HistoryOwnerProbe(history: history, bodyCounter: bodyCounter)
        )
        host.view.frame = CGRect(x: 0, y: 0, width: 240, height: 40)
        host.view.layoutSubtreeIfNeeded()

        let initialBodyCount = bodyCounter.evaluations
        XCTAssertGreaterThan(initialBodyCount, 0)

        history.push(NavigationLocation(filePath: "/project/first.swift", line: nil))
        history.push(NavigationLocation(filePath: "/project/second.swift", line: nil))
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        host.view.layoutSubtreeIfNeeded()

        XCTAssertEqual(
            bodyCounter.evaluations,
            initialBodyCount,
            "History publications should update the status controls without rebuilding their owner"
        )
    }

    func testObservedHistoryInvalidatesItsOwningView() {
        let history = NavigationHistory()
        let bodyCounter = EditorBodyCounter()
        let host = NSHostingController(
            rootView: ObservingHistoryOwnerProbe(history: history, bodyCounter: bodyCounter)
        )
        host.view.frame = CGRect(x: 0, y: 0, width: 240, height: 40)
        host.view.layoutSubtreeIfNeeded()

        let initialBodyCount = bodyCounter.evaluations
        history.push(NavigationLocation(filePath: "/project/first.swift", line: nil))
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        host.view.layoutSubtreeIfNeeded()

        // Negative control: this is the owner-level @StateObject shape that
        // the production editor used before the invalidation was narrowed.
        XCTAssertGreaterThan(bodyCounter.evaluations, initialBodyCount)
    }

    func testEditorOwnsNavigationHistoryWithoutObservingItsPublisher() throws {
        let source = try String(
            contentsOf: repositoryRoot.appendingPathComponent(
                "Sources/BurinApp/Views/Editor/Shell/EditorView+Subviews.swift"
            ),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("@State var navigationHistory = NavigationHistory()"))
        XCTAssertFalse(source.contains("@StateObject var navigationHistory = NavigationHistory()"))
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
}

@MainActor
private final class EditorBodyCounter {
    var evaluations = 0
}

private struct HistoryOwnerProbe: View {
    @State private var history: NavigationHistory
    let bodyCounter: EditorBodyCounter

    init(history: NavigationHistory, bodyCounter: EditorBodyCounter) {
        _history = State(initialValue: history)
        self.bodyCounter = bodyCounter
    }

    var body: some View {
        bodyCounter.evaluations += 1
        return NavigationHistoryControls(
            history: history,
            onNavigateBack: {},
            onNavigateForward: {}
        )
    }
}

private struct ObservingHistoryOwnerProbe: View {
    @StateObject private var history: NavigationHistory
    let bodyCounter: EditorBodyCounter

    init(history: NavigationHistory, bodyCounter: EditorBodyCounter) {
        _history = StateObject(wrappedValue: history)
        self.bodyCounter = bodyCounter
    }

    var body: some View {
        bodyCounter.evaluations += 1
        return NavigationHistoryControls(
            history: history,
            onNavigateBack: {},
            onNavigateForward: {}
        )
    }
}
