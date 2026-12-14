import XCTest
@testable import BurinCompanionKit

final class AtlasTests: XCTestCase {
    /// The Harn pipeline writes the atlas and this kit reads it; both are
    /// pinned to the one example file in `spec/atlas`.
    func testSharedExampleDecodes() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("spec/atlas/atlas-v1.example.json")
        let atlas = try Atlas.decode(Data(contentsOf: url))
        // The Harn atlas builder writes this file byte for byte (test_atlas.harn).
        XCTAssertEqual(atlas.project.name, "atlas-fixture")
        XCTAssertEqual(atlas.source?.indexSeq, 0)
        XCTAssertNotNil(atlas.generatedAt)
        XCTAssertEqual(atlas.nodes.first { $0.id == "." }?.parent, nil)
        XCTAssertEqual(atlas.nodes.first { $0.id == "packages/core" }?.summary, "Domain model shared by every package in the fixture.")
        XCTAssertEqual(atlas.nodes.first { $0.id == "packages/ui" }?.summaryStale, true)
        XCTAssertEqual(atlas.edges.count, 3)
    }

    /// A newer atlas must be refused, not misread by an older iPad build.
    func testOtherSchemaIsRefused() {
        let data = Data(#"{"schema":"burin.atlas.v2","project":{"name":"x"},"nodes":[]}"#.utf8)
        XCTAssertThrowsError(try Atlas.decode(data))
    }

    private func node(_ id: String, _ parent: String?, _ kind: AtlasNode.Kind = .module) -> AtlasNode {
        AtlasNode(id: id, parent: parent, kind: kind, label: id, files: 1, languages: [])
    }

    /// Imports between files deep inside two folders show as one line
    /// between those folders, weighted by every import folded into it.
    func testDescendantImportsFoldOntoVisibleFolders() {
        let atlas = Atlas(project: .init(name: "p"), nodes: [
            node(".", nil, .group), node("app", ".", .group), node("app/ui", "app"), node("app/net", "app"), node("core", ".")
        ], edges: [
            AtlasEdge(from: "app/ui", to: "core", weight: 3),
            AtlasEdge(from: "app/net", to: "core", weight: 2),
            AtlasEdge(from: "app/ui", to: "app/net", weight: 9)
        ])
        let layout = AtlasLayout.layout(atlas, focus: ".")
        XCTAssertEqual(layout.boxes.map(\.id).sorted(), ["app", "core"])
        XCTAssertEqual(layout.lines.count, 1, "imports inside one folder are not drawn at this level")
        XCTAssertEqual(layout.lines.first?.weight, 5)
        let row = Dictionary(uniqueKeysWithValues: layout.boxes.map { ($0.id, $0.row) })
        XCTAssertLessThan(row["app"]!, row["core"]!, "code sits above what it imports")
    }

    /// An import cycle must still lay out, with the closing edge marked so it
    /// can be drawn against the page's direction.
    func testCycleLaysOutAndIsMarked() {
        let atlas = Atlas(project: .init(name: "p"), nodes: [node(".", nil, .group), node("a", "."), node("b", "."), node("c", ".")], edges: [
            AtlasEdge(from: "a", to: "b", weight: 1), AtlasEdge(from: "b", to: "c", weight: 1), AtlasEdge(from: "c", to: "a", weight: 1)
        ])
        let layout = AtlasLayout.layout(atlas, focus: ".")
        XCTAssertEqual(layout.boxes.count, 3)
        XCTAssertEqual(layout.lines.filter(\.upward).count, 1)
        XCTAssertEqual(Set(layout.boxes.map(\.row)).count, 3)
    }

    /// A flat folder of many unrelated modules wraps instead of becoming one
    /// row wider than the screen.
    func testWideRowWraps() {
        let children = (0..<12).map { node("m\($0)", ".") }
        let layout = AtlasLayout.layout(Atlas(project: .init(name: "p"), nodes: [node(".", nil, .group)] + children, edges: []), focus: ".")
        XCTAssertEqual(Set(layout.boxes.map(\.row)).count, 3)
        XCTAssertEqual(Set(layout.boxes.map(\.layer)), [0], "wrapped rows stay one layer")
        let metrics = AtlasLayout.Metrics()
        XCTAssertLessThanOrEqual(layout.size.width, 5 * metrics.boxWidth + 4 * metrics.columnGap)
    }

    /// A project wrapped in a single folder opens at the first real level.
    func testStartingFocusSkipsSingleWrapperFolders() {
        let atlas = Atlas(project: .init(name: "p"), nodes: [node(".", nil, .group), node("repo", ".", .group), node("repo/a", "repo"), node("repo/b", "repo")], edges: [])
        XCTAssertEqual(atlas.startingFocus, "repo")
        XCTAssertEqual(atlas.ancestry(of: "repo/a").map(\.id), [".", "repo", "repo/a"])
    }
}
