import XCTest
@testable import CanvasCore

final class CanvasCommentTests: XCTestCase {
    func testApplyAddComment() {
        var doc = CanvasDocumentData(id: "canvas-1", siteId: "site")
        let comment = CanvasComment(
            id: "comment-1",
            canvasId: doc.id,
            body: "Check this region",
            anchor: CanvasCommentAnchor(x: 10, y: 20, elementIds: ["1@site"]),
            createdBySite: "site"
        )

        doc.apply(CanvasOp(
            canvasId: doc.id,
            kind: .addComment,
            elementId: comment.id,
            timestamp: 1,
            site: "site",
            commentSnapshot: comment
        ))

        XCTAssertEqual(doc.visibleComments.count, 1)
        XCTAssertEqual(doc.comments["comment-1"]?.body, "Check this region")
        XCTAssertEqual(doc.comments["comment-1"]?.anchor.elementIds, ["1@site"])
    }

    func testResolveAndReopenCommentPreservesHistory() {
        var doc = documentWithComment()

        doc.apply(CanvasOp(
            canvasId: doc.id,
            kind: .setCommentProperty,
            elementId: "comment-1",
            timestamp: 2,
            site: "site",
            propertyName: "state",
            propertyValue: .string(CanvasCommentState.resolved.rawValue),
            previousValue: .string(CanvasCommentState.open.rawValue)
        ))
        XCTAssertEqual(doc.comments["comment-1"]?.state, .resolved)
        XCTAssertEqual(doc.visibleComments.count, 1)

        doc.apply(CanvasOp(
            canvasId: doc.id,
            kind: .setCommentProperty,
            elementId: "comment-1",
            timestamp: 3,
            site: "site",
            propertyName: "state",
            propertyValue: .string(CanvasCommentState.open.rawValue),
            previousValue: .string(CanvasCommentState.resolved.rawValue)
        ))

        XCTAssertEqual(doc.comments["comment-1"]?.state, .open)
        XCTAssertFalse(doc.comments["comment-1"]?.isDeleted ?? true)
    }

    func testCommentThreadIdAssociation() {
        var doc = documentWithComment()

        doc.apply(CanvasOp(
            canvasId: doc.id,
            kind: .setCommentProperty,
            elementId: "comment-1",
            timestamp: 2,
            site: "site",
            propertyName: "threadId",
            propertyValue: .string("thread-123"),
            previousValue: .string("")
        ))

        XCTAssertEqual(doc.comments["comment-1"]?.threadId, "thread-123")
    }

    func testCommentOpInverseRestoresPriorState() {
        let op = CanvasOp(
            canvasId: "canvas-1",
            kind: .setCommentProperty,
            elementId: "comment-1",
            timestamp: 2,
            site: "site",
            propertyName: "state",
            propertyValue: .string(CanvasCommentState.resolved.rawValue),
            previousValue: .string(CanvasCommentState.open.rawValue)
        )

        let inverse = op.inverse()

        XCTAssertEqual(inverse.kind, .setCommentProperty)
        XCTAssertEqual(inverse.propertyValue, .string(CanvasCommentState.open.rawValue))
        XCTAssertEqual(inverse.previousValue, .string(CanvasCommentState.resolved.rawValue))
    }

    func testLegacyDocumentWithoutCommentsDecodesWithEmptyCommentSet() throws {
        let data = Data("""
        {
          "id": "canvas-1",
          "name": "Legacy Canvas",
          "siteId": "site",
          "clock": { "counter": 0 },
          "elements": {},
          "createdAt": 0,
          "updatedAt": 0,
          "viewportX": 0,
          "viewportY": 0,
          "viewportZoom": 1
        }
        """.utf8)

        let document = try JSONDecoder().decode(CanvasDocumentData.self, from: data)

        XCTAssertEqual(document.id, "canvas-1")
        XCTAssertTrue(document.comments.isEmpty)
    }

    // MARK: - Last-writer-wins convergence for comment mutations

    func testConcurrentCommentBodySetsConvergeRegardlessOfOrder() {
        let newer = commentPropertyOp(name: "body", value: .string("from-A"), timestamp: 5, site: "A")
        let older = commentPropertyOp(name: "body", value: .string("from-B"), timestamp: 3, site: "B")

        var forward = documentWithSeededComment()
        forward.apply(newer)
        forward.apply(older)

        var reverse = documentWithSeededComment()
        reverse.apply(older)
        reverse.apply(newer)

        XCTAssertEqual(forward.comments["comment-1"]?.body, reverse.comments["comment-1"]?.body)
        XCTAssertEqual(forward.comments["comment-1"]?.body, "from-A", "newest timestamp wins")
    }

    func testConcurrentCommentBodyTieBrokenBySite() {
        let lowSite = commentPropertyOp(name: "body", value: .string("from-A"), timestamp: 5, site: "A")
        let highSite = commentPropertyOp(name: "body", value: .string("from-B"), timestamp: 5, site: "B")

        var forward = documentWithSeededComment()
        forward.apply(lowSite)
        forward.apply(highSite)

        var reverse = documentWithSeededComment()
        reverse.apply(highSite)
        reverse.apply(lowSite)

        XCTAssertEqual(forward.comments["comment-1"]?.body, reverse.comments["comment-1"]?.body)
        XCTAssertEqual(forward.comments["comment-1"]?.body, "from-B", "higher site id breaks the tie")
    }

    func testStaleCommentWriteIsRejected() {
        var doc = documentWithSeededComment()
        doc.apply(commentPropertyOp(name: "body", value: .string("new"), timestamp: 5, site: "B"))
        doc.apply(commentPropertyOp(name: "body", value: .string("stale"), timestamp: 2, site: "A"))

        XCTAssertEqual(doc.comments["comment-1"]?.body, "new")
    }

    func testConcurrentDistinctFieldWritesBothSurvive() {
        // Different fields must merge independently — a single comment-level
        // stamp would let the later-stamped field suppress the other in one
        // arrival order but not the reverse, diverging.
        let body = commentPropertyOp(name: "body", value: .string("edited"), timestamp: 5, site: "A")
        let state = commentPropertyOp(
            name: "state",
            value: .string(CanvasCommentState.resolved.rawValue),
            timestamp: 3,
            site: "B"
        )

        var forward = documentWithSeededComment()
        forward.apply(body)
        forward.apply(state)

        var reverse = documentWithSeededComment()
        reverse.apply(state)
        reverse.apply(body)

        for doc in [forward, reverse] {
            XCTAssertEqual(doc.comments["comment-1"]?.body, "edited")
            XCTAssertEqual(doc.comments["comment-1"]?.state, .resolved)
        }
    }

    func testConcurrentDeleteAndReopenConvergeOnSameField() {
        // deleteComment and setCommentProperty("isDeleted") compete on one field.
        let delete = CanvasOp(
            canvasId: "canvas-1",
            kind: .deleteComment,
            elementId: "comment-1",
            timestamp: 3,
            site: "A"
        )
        let undelete = commentPropertyOp(name: "isDeleted", value: .bool(false), timestamp: 5, site: "B")

        var forward = documentWithSeededComment()
        forward.apply(delete)
        forward.apply(undelete)

        var reverse = documentWithSeededComment()
        reverse.apply(undelete)
        reverse.apply(delete)

        XCTAssertEqual(forward.comments["comment-1"]?.isDeleted, reverse.comments["comment-1"]?.isDeleted)
        XCTAssertEqual(forward.comments["comment-1"]?.isDeleted, false, "newer un-delete wins")
    }

    private func commentPropertyOp(
        name: String,
        value: CodableValue,
        timestamp: UInt64,
        site: String
    ) -> CanvasOp {
        CanvasOp(
            canvasId: "canvas-1",
            kind: .setCommentProperty,
            elementId: "comment-1",
            timestamp: timestamp,
            site: site,
            propertyName: name,
            propertyValue: value
        )
    }

    /// A document whose comment was created through `addComment` (so its field
    /// stamps are seeded by the creation op), matching the real op flow.
    private func documentWithSeededComment() -> CanvasDocumentData {
        var doc = CanvasDocumentData(id: "canvas-1", siteId: "seed")
        doc.apply(CanvasOp(
            canvasId: doc.id,
            kind: .addComment,
            elementId: "comment-1",
            timestamp: 1,
            site: "seed",
            commentSnapshot: CanvasComment(
                id: "comment-1",
                canvasId: doc.id,
                body: "original",
                anchor: CanvasCommentAnchor(x: 10, y: 20),
                createdBySite: "seed"
            )
        ))
        return doc
    }

    private func documentWithComment() -> CanvasDocumentData {
        var doc = CanvasDocumentData(id: "canvas-1", siteId: "site")
        let comment = CanvasComment(
            id: "comment-1",
            canvasId: doc.id,
            body: "Check this region",
            anchor: CanvasCommentAnchor(x: 10, y: 20),
            createdBySite: "site"
        )
        doc.comments[comment.id] = comment
        return doc
    }
}
