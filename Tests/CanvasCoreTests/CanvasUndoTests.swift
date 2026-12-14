import XCTest
#if canImport(CoreGraphics)
    import CoreGraphics
#endif
@testable import CanvasCore

final class CanvasUndoTests: XCTestCase {
    func testUndoAddElement() throws {
        let undo = CanvasUndoManager()
        var doc = CanvasDocumentData(siteId: "test")
        let elId = ElementID(counter: 1, site: "test")
        let el = CanvasElement.shape(
            id: elId, kind: .rectangle,
            frame: CGRect(x: 0, y: 0, width: 100, height: 50),
            timestamp: 1, site: "test"
        )

        let op = CanvasOp(
            canvasId: doc.id,
            kind: .addElement,
            elementId: elId.stringKey,
            timestamp: 1,
            site: "test",
            elementSnapshot: el
        )
        doc.apply(op)
        undo.record(op)
        XCTAssertEqual(doc.visibleElements.count, 1)

        // Undo should delete the element
        let inverses = undo.undo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId)
        XCTAssertNotNil(inverses)
        for inv in try XCTUnwrap(inverses) {
            doc.apply(inv)
        }
        XCTAssertEqual(doc.visibleElements.count, 0)
        XCTAssertTrue(doc.elements[elId.stringKey]?.isDeleted.value == true)
    }

    func testRedoRestoresElement() throws {
        let undo = CanvasUndoManager()
        var doc = CanvasDocumentData(siteId: "test")
        let elId = ElementID(counter: 1, site: "test")
        let el = CanvasElement.shape(
            id: elId, kind: .circle,
            frame: CGRect(x: 0, y: 0, width: 80, height: 80),
            timestamp: 1, site: "test"
        )

        let op = CanvasOp(
            canvasId: doc.id,
            kind: .addElement,
            elementId: elId.stringKey,
            timestamp: 1,
            site: "test",
            elementSnapshot: el
        )
        doc.apply(op)
        undo.record(op)

        // Undo
        let inverses = try XCTUnwrap(undo.undo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId))
        for inv in inverses {
            doc.apply(inv)
        }
        XCTAssertEqual(doc.visibleElements.count, 0)

        // Redo
        let redos = try XCTUnwrap(undo.redo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId))
        for r in redos {
            doc.apply(r)
        }
        XCTAssertEqual(doc.visibleElements.count, 1)
    }

    func testUndoDeleteElementRestoresIt() throws {
        let undo = CanvasUndoManager()
        var doc = CanvasDocumentData(siteId: "test")
        let elId = ElementID(counter: 1, site: "test")
        let el = CanvasElement.shape(
            id: elId, kind: .rectangle,
            frame: CGRect(x: 0, y: 0, width: 100, height: 50),
            timestamp: 1, site: "test"
        )
        doc.elements[elId.stringKey] = el

        let deleteOp = CanvasOp(
            canvasId: doc.id,
            kind: .deleteElement,
            elementId: elId.stringKey,
            timestamp: 2,
            site: "test"
        )
        doc.apply(deleteOp)
        undo.record(deleteOp)
        XCTAssertEqual(doc.visibleElements.count, 0)

        // Undo should restore the element (clear the tombstone)
        let inverses = try XCTUnwrap(undo.undo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId))
        for inv in inverses {
            doc.apply(inv)
        }
        XCTAssertEqual(doc.visibleElements.count, 1)
        XCTAssertEqual(doc.elements[elId.stringKey]?.isDeleted.value, false)

        // Redo should delete it again
        let redos = try XCTUnwrap(undo.redo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId))
        for r in redos {
            doc.apply(r)
        }
        XCTAssertEqual(doc.visibleElements.count, 0)
        XCTAssertEqual(doc.elements[elId.stringKey]?.isDeleted.value, true)
    }

    func testUndoDeleteCommentRestoresIt() throws {
        let undo = CanvasUndoManager()
        var doc = CanvasDocumentData(siteId: "test")
        let comment = CanvasComment(
            id: "comment-1",
            canvasId: doc.id,
            body: "Look here",
            anchor: CanvasCommentAnchor(x: 10, y: 20, elementIds: []),
            createdBySite: "test"
        )
        doc.comments[comment.id] = comment

        let deleteOp = CanvasOp(
            canvasId: doc.id,
            kind: .deleteComment,
            elementId: comment.id,
            timestamp: 2,
            site: "test"
        )
        doc.apply(deleteOp)
        undo.record(deleteOp)
        XCTAssertEqual(doc.comments[comment.id]?.isDeleted, true)
        XCTAssertEqual(doc.visibleComments.count, 0)

        // Undo should restore the comment
        let inverses = try XCTUnwrap(undo.undo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId))
        XCTAssertNotEqual(inverses[0].id, deleteOp.id)
        XCTAssertGreaterThan(inverses[0].timestamp, deleteOp.timestamp)
        for inv in inverses {
            doc.apply(inv)
        }
        XCTAssertEqual(doc.comments[comment.id]?.isDeleted, false)
        XCTAssertEqual(doc.visibleComments.count, 1)

        // Redo should delete it again
        let redos = try XCTUnwrap(undo.redo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId))
        XCTAssertNotEqual(redos[0].id, deleteOp.id)
        XCTAssertGreaterThan(redos[0].timestamp, inverses[0].timestamp)
        for r in redos {
            doc.apply(r)
        }
        XCTAssertEqual(doc.comments[comment.id]?.isDeleted, true)
        XCTAssertEqual(doc.visibleComments.count, 0)

        let secondUndo = try XCTUnwrap(
            undo.undo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId)
        )
        for op in secondUndo {
            doc.apply(op)
        }
        XCTAssertEqual(doc.visibleComments.count, 1)
    }

    func testRedoAddCommentPreservesNewerFields() throws {
        let undo = CanvasUndoManager()
        var doc = CanvasDocumentData(siteId: "local")
        let comment = CanvasComment(
            id: "comment-1",
            canvasId: doc.id,
            body: "Original",
            anchor: CanvasCommentAnchor(x: 10, y: 20),
            createdBySite: "local"
        )
        let add = CanvasOp(
            canvasId: doc.id,
            kind: .addComment,
            elementId: comment.id,
            timestamp: 1,
            site: "local",
            commentSnapshot: comment
        )
        doc.apply(add)
        undo.record(add)

        let newerThread = CanvasOp(
            canvasId: doc.id,
            kind: .setCommentProperty,
            elementId: comment.id,
            timestamp: 2,
            site: "remote",
            propertyName: "threadId",
            propertyValue: .string("thread-2")
        )
        doc.apply(newerThread)

        for op in try XCTUnwrap(
            undo.undo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId)
        ) {
            doc.apply(op)
        }
        for op in try XCTUnwrap(
            undo.redo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId)
        ) {
            doc.apply(op)
        }

        XCTAssertEqual(doc.visibleComments.count, 1)
        XCTAssertEqual(doc.comments[comment.id]?.threadId, "thread-2")
    }

    func testDelayedElementWriteCannotOverwriteNewerRegister() {
        var doc = CanvasDocumentData(siteId: "local")
        let elementId = ElementID(counter: 1, site: "local")
        doc.elements[elementId.stringKey] = CanvasElement.shape(
            id: elementId,
            kind: .rectangle,
            frame: CGRect(x: 0, y: 0, width: 100, height: 50),
            timestamp: 1,
            site: "local"
        )
        let newer = CanvasOp(
            canvasId: doc.id,
            kind: .setProperty,
            elementId: elementId.stringKey,
            timestamp: 10,
            site: "remote",
            propertyName: "x",
            propertyValue: .double(100)
        )
        let delayed = CanvasOp(
            canvasId: doc.id,
            kind: .setProperty,
            elementId: elementId.stringKey,
            timestamp: 5,
            site: "local",
            propertyName: "x",
            propertyValue: .double(50)
        )

        doc.apply(newer)
        doc.apply(delayed)

        XCTAssertEqual(doc.elements[elementId.stringKey]?.x.value, 100)
    }

    func testUndoSetProperty() throws {
        let undo = CanvasUndoManager()
        var doc = CanvasDocumentData(siteId: "test")
        let elId = ElementID(counter: 1, site: "test")
        let el = CanvasElement.shape(
            id: elId, kind: .rectangle,
            frame: CGRect(x: 0, y: 0, width: 100, height: 50),
            timestamp: 1, site: "test"
        )
        doc.elements[elId.stringKey] = el

        let op = CanvasOp(
            canvasId: doc.id,
            kind: .setProperty,
            elementId: elId.stringKey,
            timestamp: 2,
            site: "test",
            propertyName: "x",
            propertyValue: .double(200),
            previousValue: .double(0)
        )
        doc.apply(op)
        undo.record(op)
        XCTAssertEqual(doc.elements[elId.stringKey]?.x.value, 200)

        // Undo should restore original value
        let inverses = try XCTUnwrap(undo.undo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId))
        for inv in inverses {
            doc.apply(inv)
        }
        XCTAssertEqual(doc.elements[elId.stringKey]?.x.value, 0)
    }

    func testGroupedUndo() throws {
        let undo = CanvasUndoManager()
        var doc = CanvasDocumentData(siteId: "test")
        let elId = ElementID(counter: 1, site: "test")
        let el = CanvasElement.shape(
            id: elId, kind: .rectangle,
            frame: CGRect(x: 0, y: 0, width: 100, height: 50),
            timestamp: 1, site: "test"
        )
        doc.elements[elId.stringKey] = el

        // Simulate a drag: multiple property changes in one group
        undo.beginGroup()
        for i in 1 ... 5 {
            let op = CanvasOp(
                canvasId: doc.id,
                kind: .setProperty,
                elementId: elId.stringKey,
                timestamp: UInt64(i + 1),
                site: "test",
                propertyName: "x",
                propertyValue: .double(Double(i * 10)),
                previousValue: .double(Double((i - 1) * 10))
            )
            doc.apply(op)
            undo.record(op)
        }
        undo.endGroup()

        XCTAssertEqual(doc.elements[elId.stringKey]?.x.value, 50)

        // Single undo should revert the entire drag
        let inverses = try XCTUnwrap(undo.undo(nextTimestamp: { doc.clock.tick() }, site: doc.siteId))
        XCTAssertEqual(inverses.count, 5)
        XCTAssertEqual(Set(inverses.map(\.id)).count, 5)
        XCTAssertEqual(Set(inverses.map(\.timestamp)).count, 5)
        for inv in inverses {
            doc.apply(inv)
        }
        XCTAssertEqual(doc.elements[elId.stringKey]?.x.value, 0)
    }

    func testCanUndoCanRedo() {
        let undo = CanvasUndoManager()
        XCTAssertFalse(undo.canUndo)
        XCTAssertFalse(undo.canRedo)

        let op = CanvasOp(
            canvasId: "test",
            kind: .addElement,
            elementId: "1@test",
            timestamp: 1,
            site: "test"
        )
        undo.record(op)
        XCTAssertTrue(undo.canUndo)
        XCTAssertFalse(undo.canRedo)

        var timestamp: UInt64 = 1
        _ = undo.undo(
            nextTimestamp: {
                timestamp += 1
                return timestamp
            },
            site: "test"
        )
        XCTAssertFalse(undo.canUndo)
        XCTAssertTrue(undo.canRedo)
    }

    func testNewRecordClearsRedoStack() {
        let undo = CanvasUndoManager()
        let op1 = CanvasOp(
            canvasId: "test", kind: .addElement,
            elementId: "1@test", timestamp: 1, site: "test"
        )
        let op2 = CanvasOp(
            canvasId: "test", kind: .addElement,
            elementId: "2@test", timestamp: 2, site: "test"
        )
        undo.record(op1)
        var timestamp: UInt64 = 2
        _ = undo.undo(
            nextTimestamp: {
                timestamp += 1
                return timestamp
            },
            site: "test"
        )
        XCTAssertTrue(undo.canRedo)

        undo.record(op2)
        XCTAssertFalse(undo.canRedo, "New record should clear redo stack")
    }
}
