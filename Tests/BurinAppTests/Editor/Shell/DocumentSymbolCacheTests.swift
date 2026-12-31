import LSPClient
import XCTest
@testable import BurinApp

@MainActor
final class DocumentSymbolCacheTests: XCTestCase {
    private var requests: [String] = []

    private func symbols(_ cache: DocumentSymbolCache, _ path: String, returning names: [String]) async -> [String] {
        await cache.symbols(for: path) { path in
            self.requests.append(path)
            await Task.yield()
            return names.map(Self.symbol)
        }.map(\.name)
    }

    func testAsksOncePerVersionAndFile() async {
        let cache = DocumentSymbolCache()
        for _ in 0..<5 { _ = await symbols(cache, "/a.swift", returning: ["one"]) }
        XCTAssertEqual(requests, ["/a.swift"])

        cache.documentChanged("/a.swift")
        let updated = await symbols(cache, "/a.swift", returning: ["two"])
        XCTAssertEqual(updated, ["two"])
        _ = await symbols(cache, "/b.swift", returning: ["three"])
        XCTAssertEqual(requests, ["/a.swift", "/a.swift", "/b.swift"])
    }

    func testCaretMovesDuringARequestShareIt() async {
        let cache = DocumentSymbolCache()
        let first = Task { await symbols(cache, "/a.swift", returning: ["one"]) }
        let second = Task { await symbols(cache, "/a.swift", returning: ["one"]) }
        let results = await [first.value, second.value]
        XCTAssertEqual(results, [["one"], ["one"]])
        XCTAssertEqual(requests.count, 1)
    }

    func testEmptyAnswerIsAskedForAgain() async {
        let patient = DocumentSymbolCache(emptyRetryInterval: .seconds(60))
        for _ in 0..<2 { _ = await symbols(patient, "/a.swift", returning: []) }
        XCTAssertEqual(requests.count, 1)

        let eager = DocumentSymbolCache(emptyRetryInterval: .zero)
        for _ in 0..<2 { _ = await symbols(eager, "/a.swift", returning: []) }
        XCTAssertEqual(requests.count, 3)
    }

    private static func symbol(_ name: String) -> LSPSymbolInfo {
        let start = LSPPosition(line: 0, character: 0)
        return LSPSymbolInfo(name: name, kind: 5, location: LSPLocation(uri: "", range: LSPRange(start: start, end: start)))
    }
}
