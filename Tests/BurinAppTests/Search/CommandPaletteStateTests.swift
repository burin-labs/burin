import BurinCore
import Combine
import XCTest
@testable import BurinApp

/// The latest-query rule and the reuse of the project file list.
@MainActor
final class CommandPaletteStateTests: XCTestCase {
    private var root = ""
    private let events = ManualFileSystemEvents()

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "BurinPalette_\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        for index in 0..<200 { createFile("alpha\(index).swift") }
        createFile("beta-longest-name.swift")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    private func createFile(_ name: String) {
        XCTAssertTrue(FileManager.default.createFile(atPath: "\(root)/\(name)", contents: nil))
    }

    private func makeStore() -> CommandPaletteFileStore {
        let store = CommandPaletteFileStore()
        store.makeWatcher = { [events] _ in FileSystemWatcher(events: events) }
        return store
    }

    private struct TimedOut: Error { let what: String }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition() {
            guard Date() < deadline else { throw TimedOut(what: what) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func testOnlyResultsForTheLatestTextArePublished() async throws {
        let state = CommandPaletteState()
        state.open(rootPath: root, files: makeStore())
        try await wait("first results") { !state.isFileResultsPending }

        var published: [(text: String, first: String?)] = []
        let observation = state.$fileResults.dropFirst().sink { [weak state] results in
            published.append((state?.searchText ?? "", results.first?.relativePath))
        }
        defer { observation.cancel() }
        for _ in 0..<50 {
            state.updateQuery("")
            try await wait("results for no text") { !state.isFileResultsPending }
            state.updateQuery("alpha")
            // Let the first ranking start, and sometimes finish, before the next letter.
            await Task.yield()
            state.updateQuery("beta")
            try await wait("results for beta") { !state.isFileResultsPending }
            XCTAssertEqual(state.fileResults.map(\.relativePath), ["beta-longest-name.swift"])
        }
        XCTAssertGreaterThanOrEqual(published.count, 99, "The first empty text was already answered")
        for result in published {
            XCTAssertTrue(result.first?.hasPrefix(result.text) == true, "\(result) answers other text")
        }
    }

    func testReturnWaitsForTheTypedTextAndTypingWithdrawsIt() async throws {
        let state = CommandPaletteState()
        state.open(rootPath: root, files: makeStore())
        try await wait("first results") { !state.isFileResultsPending }
        var opened: [String] = []

        state.updateQuery("beta")
        XCTAssertTrue(state.isFileResultsPending)
        XCTAssertNotEqual(state.fileResults.first?.relativePath, "beta-longest-name.swift")
        state.openSelectedFile { opened.append($0.relativePath) }
        XCTAssertEqual(opened, [], "Return must not open a row that answers earlier text")
        try await wait("the file to open") { !opened.isEmpty }
        XCTAssertEqual(opened, ["beta-longest-name.swift"])

        state.updateQuery("alpha")
        state.openSelectedFile { opened.append($0.relativePath) }
        state.updateQuery("beta")
        try await wait("results for beta") { !state.isFileResultsPending }
        XCTAssertEqual(opened, ["beta-longest-name.swift"], "Typing again withdraws the earlier Return")
    }

    func testReopeningReusesTheListUntilAFileChanges() async throws {
        let store = makeStore()
        store.open(root: root) {}
        try await wait("the first list") { store.index != nil && !store.isReading }
        store.close()

        store.open(root: root) {}
        XCTAssertFalse(store.isReading, "Nothing changed, so the list is reused")
        store.close()

        // Changed while closed: the reopened palette reads the project again.
        createFile("closed.swift")
        events.report(["\(root)/closed.swift"])
        await Task.yield()
        try await wait("the change to arrive") {
            store.open(root: self.root) {}
            defer { store.close() }
            return store.isReading
        }
        try await wait("closed.swift") { store.index?.relativePaths.contains("closed.swift") == true }

        // Changed while open: the list updates in place.
        var updates = 0
        store.open(root: root) { updates += 1 }
        createFile("open.swift")
        events.report(["\(root)/open.swift"])
        try await wait("open.swift") { store.index?.relativePaths.contains("open.swift") == true }
        XCTAssertGreaterThan(updates, 0)
    }

    func testAnUpdatedListKeepsTheSelectedFile() async throws {
        let state = CommandPaletteState()
        state.open(rootPath: root, files: makeStore())
        state.updateQuery("alpha1")
        try await wait("results") { !state.isFileResultsPending }
        state.moveSelection(by: 2, count: state.fileResults.count)
        let selected = state.fileResults[state.selectedIndex].path

        createFile("alpha1.md") // ranks above the selected row
        events.report(["\(root)/alpha1.md"])
        try await wait("the new file") { state.fileResults.contains { $0.relativePath == "alpha1.md" } }
        XCTAssertEqual(state.fileResults[state.selectedIndex].path, selected)
        XCTAssertEqual(state.selectedIndex, 3)
    }
}
