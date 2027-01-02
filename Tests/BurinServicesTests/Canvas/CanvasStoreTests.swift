import XCTest
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import BurinServices
import CanvasCore
import CollaborationEngine

final class CanvasStoreTests: XCTestCase {

    var tempDir: String!
    var store: CanvasStore!

    override func setUp() {
        super.setUp()
        tempDir = NSTemporaryDirectory() + "burin-canvas-test-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(
            atPath: tempDir, withIntermediateDirectories: true
        )
        store = CanvasStore(projectRoot: tempDir, siteId: SiteID("test01"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    func testCreateCanvas() {
        let canvas = store.createCanvas(name: "Test", associatedPath: "src/main.swift")
        XCTAssertEqual(canvas.name, "Test")
        XCTAssertEqual(canvas.associatedPath, "src/main.swift")
        XCTAssertEqual(canvas.siteId, "test01")
        XCTAssertTrue(canvas.elements.isEmpty)
    }

    func testListCanvases() {
        _ = store.createCanvas(name: "Canvas A")
        _ = store.createCanvas(name: "Canvas B")
        let list = store.listCanvases()
        XCTAssertEqual(list.count, 2)
        let names = Set(list.map(\.name))
        XCTAssertTrue(names.contains("Canvas A"))
        XCTAssertTrue(names.contains("Canvas B"))
    }

    func testLoadCanvas() {
        let created = store.createCanvas(name: "Loadable")
        // Clear in-memory cache by creating a new store
        let store2 = CanvasStore(projectRoot: tempDir, siteId: SiteID("test01"))
        let loaded = store2.load(canvasId: created.id)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.name, "Loadable")
    }

    func testApplyOpAndReload() {
        let canvas = store.createCanvas(name: "With Ops")
        let elId = ElementID(counter: 1, site: "test01")
        let el = CanvasElement.shape(
            id: elId, kind: .rectangle,
            frame: CGRect(x: 10, y: 20, width: 100, height: 50),
            timestamp: 1, site: "test01"
        )

        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .addElement,
            elementId: elId.stringKey,
            timestamp: 1,
            site: "test01",
            elementSnapshot: el
        ))

        // Reload from disk with a fresh store
        let store2 = CanvasStore(projectRoot: tempDir, siteId: SiteID("test01"))
        let loaded = store2.load(canvasId: canvas.id)
        XCTAssertEqual(loaded?.elements.count, 1)
        XCTAssertEqual(loaded?.elements[elId.stringKey]?.shapeKind.value, "rectangle")
    }

    func testOplogPreservesWhitespaceInsideStringValues() {
        let canvas = store.createCanvas(name: "Whitespace")
        let elId = ElementID(counter: 1, site: "test01")
        let el = CanvasElement.text(
            id: elId,
            position: CanvasPoint(x: 0, y: 0),
            text: "",
            timestamp: 1,
            site: "test01"
        )

        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .addElement,
            elementId: elId.stringKey,
            timestamp: 1,
            site: "test01",
            elementSnapshot: el
        ))
        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .setProperty,
            elementId: elId.stringKey,
            timestamp: 2,
            site: "test01",
            propertyName: "label",
            propertyValue: .string("two  spaces")
        ))

        let store2 = CanvasStore(projectRoot: tempDir, siteId: SiteID("test01"))
        let loaded = store2.load(canvasId: canvas.id)
        XCTAssertEqual(loaded?.elements[elId.stringKey]?.label.value, "two  spaces")
    }

    func testReloadReplaysLowerCounterOpsFromOtherSitesAfterCompaction() {
        let canvas = store.createCanvas(name: "Cross Site")
        let firstId = ElementID(counter: 100, site: "test01")
        let first = CanvasElement.shape(
            id: firstId,
            kind: .rectangle,
            frame: CGRect(x: 0, y: 0, width: 10, height: 10),
            timestamp: 100,
            site: "test01"
        )
        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .addElement,
            elementId: firstId.stringKey,
            timestamp: 100,
            site: "test01",
            elementSnapshot: first
        ))
        store.compact(canvasId: canvas.id)

        let secondId = ElementID(counter: 50, site: "remote")
        let second = CanvasElement.shape(
            id: secondId,
            kind: .circle,
            frame: CGRect(x: 20, y: 20, width: 10, height: 10),
            timestamp: 50,
            site: "remote"
        )
        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .addElement,
            elementId: secondId.stringKey,
            timestamp: 50,
            site: "remote",
            elementSnapshot: second
        ))

        let store2 = CanvasStore(projectRoot: tempDir, siteId: SiteID("test01"))
        let loaded = store2.load(canvasId: canvas.id)
        XCTAssertNotNil(loaded?.elements[firstId.stringKey])
        XCTAssertNotNil(loaded?.elements[secondId.stringKey])
    }

    func testApplyOpRecreatesMissingOplogFile() throws {
        let canvas = store.createCanvas(name: "Missing Oplog")
        let oplog = "\(tempDir!)/.burin/canvas/\(canvas.id)/oplog.jsonl"
        try FileManager.default.removeItem(atPath: oplog)
        let elId = ElementID(counter: 1, site: "test01")
        let el = CanvasElement.shape(
            id: elId,
            kind: .rectangle,
            frame: CGRect(x: 0, y: 0, width: 10, height: 10),
            timestamp: 1,
            site: "test01"
        )

        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .addElement,
            elementId: elId.stringKey,
            timestamp: 1,
            site: "test01",
            elementSnapshot: el
        ))

        let store2 = CanvasStore(projectRoot: tempDir, siteId: SiteID("test01"))
        let loaded = store2.load(canvasId: canvas.id)
        XCTAssertEqual(loaded?.elements[elId.stringKey]?.shapeKind.value, "rectangle")
    }

    func testApplyCommentOpsAndReload() {
        let canvas = store.createCanvas(name: "With Comments")
        let comment = CanvasComment(
            id: "comment-1",
            canvasId: canvas.id,
            body: "Ask about this task",
            anchor: CanvasCommentAnchor(x: 40, y: 80, elementIds: ["1@test01"]),
            createdBySite: "test01"
        )

        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .addComment,
            elementId: comment.id,
            timestamp: 1,
            site: "test01",
            commentSnapshot: comment
        ))
        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .setCommentProperty,
            elementId: comment.id,
            timestamp: 2,
            site: "test01",
            propertyName: "threadId",
            propertyValue: .string("thread-1"),
            previousValue: .string("")
        ))
        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .setCommentProperty,
            elementId: comment.id,
            timestamp: 3,
            site: "test01",
            propertyName: "state",
            propertyValue: .string(CanvasCommentState.resolved.rawValue),
            previousValue: .string(CanvasCommentState.open.rawValue)
        ))

        let store2 = CanvasStore(projectRoot: tempDir, siteId: SiteID("test01"))
        let loaded = store2.load(canvasId: canvas.id)
        let loadedComment = loaded?.comments[comment.id]
        XCTAssertEqual(loadedComment?.body, "Ask about this task")
        XCTAssertEqual(loadedComment?.threadId, "thread-1")
        XCTAssertEqual(loadedComment?.state, .resolved)
        XCTAssertEqual(loadedComment?.anchor.elementIds, ["1@test01"])
    }

    func testCompaction() {
        let canvas = store.createCanvas(name: "Compact Me")
        let elId = ElementID(counter: 1, site: "test01")
        let el = CanvasElement.shape(
            id: elId, kind: .circle,
            frame: CGRect(x: 0, y: 0, width: 60, height: 60),
            timestamp: 1, site: "test01"
        )

        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .addElement,
            elementId: elId.stringKey,
            timestamp: 1,
            site: "test01",
            elementSnapshot: el
        ))

        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .setProperty,
            elementId: elId.stringKey,
            timestamp: 2,
            site: "test01",
            propertyName: "x",
            propertyValue: .double(200)
        ))

        store.compact(canvasId: canvas.id)

        // Reload — oplog should be empty, snapshot should have latest state
        let store2 = CanvasStore(projectRoot: tempDir, siteId: SiteID("test01"))
        let loaded = store2.load(canvasId: canvas.id)
        XCTAssertEqual(loaded?.elements[elId.stringKey]?.x.value, 200)
    }

    func testCompactPreservesOplogWhenSnapshotWriteFails() throws {
        let canvas = store.createCanvas(name: "Failed Compact")
        let canvasDir = "\(tempDir!)/.burin/canvas/\(canvas.id)"
        let snapshot = "\(canvasDir)/snapshot.json"
        let oplog = "\(canvasDir)/oplog.jsonl"

        let elId = ElementID(counter: 1, site: "test01")
        let el = CanvasElement.shape(
            id: elId, kind: .rectangle,
            frame: CGRect(x: 0, y: 0, width: 10, height: 10),
            timestamp: 1, site: "test01"
        )
        store.applyOp(CanvasOp(
            canvasId: canvas.id,
            kind: .addElement,
            elementId: elId.stringKey,
            timestamp: 1,
            site: "test01",
            elementSnapshot: el
        ))

        // The op must be on disk before we sabotage the snapshot write.
        let oplogBefore = try Data(contentsOf: URL(fileURLWithPath: oplog))
        XCTAssertFalse(oplogBefore.isEmpty)

        // Force the snapshot write to fail by replacing snapshot.json with a directory.
        try FileManager.default.removeItem(atPath: snapshot)
        try FileManager.default.createDirectory(
            atPath: snapshot, withIntermediateDirectories: false
        )

        store.compact(canvasId: canvas.id)

        // The oplog must NOT have been truncated, so the op survives the failed compaction.
        let oplogAfter = try Data(contentsOf: URL(fileURLWithPath: oplog))
        XCTAssertEqual(oplogAfter, oplogBefore, "oplog must survive a failed snapshot write")
    }

    func testCanvasForPath() {
        _ = store.createCanvas(name: "For Path", associatedPath: "src/App.swift")
        let found = store.canvasForPath("src/App.swift")
        XCTAssertNotNil(found)
        XCTAssertEqual(found?.name, "For Path")
    }

    func testDeleteCanvas() {
        let canvas = store.createCanvas(name: "Delete Me")
        store.deleteCanvas(canvasId: canvas.id)
        let loaded = store.load(canvasId: canvas.id)
        XCTAssertNil(loaded)
        XCTAssertEqual(store.listCanvases().count, 0)
    }
}
