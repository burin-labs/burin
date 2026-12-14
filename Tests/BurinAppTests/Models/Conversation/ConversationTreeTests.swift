import XCTest
@testable import BurinApp

@MainActor
final class ConversationTreeTests: XCTestCase {
    var tree: ConversationTree!

    override func setUp() async throws {
        try await super.setUp()
        tree = ConversationTree()
    }

    override func tearDown() async throws {
        tree = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeEntry(kind: ChatEntryKind, text: String) -> ChatEntry {
        ChatEntry(kind: kind, text: text)
    }

    // MARK: - testAppendCreatesLinearPath

    func testAppendCreatesLinearPath() {
        let e1 = makeEntry(kind: .userMessage, text: "Hello")
        let e2 = makeEntry(kind: .assistantText, text: "Hi there")
        let e3 = makeEntry(kind: .userMessage, text: "How are you?")

        tree.append(entry: e1, parentId: nil)
        tree.append(entry: e2, parentId: nil)
        tree.append(entry: e3, parentId: nil)

        let path = tree.activePath()
        XCTAssertEqual(path.count, 3)
        XCTAssertEqual(path[0].entry.text, "Hello")
        XCTAssertEqual(path[1].entry.text, "Hi there")
        XCTAssertEqual(path[2].entry.text, "How are you?")
    }

    // MARK: - testAddSiblingCreatesBranch

    func testAddSiblingCreatesBranch() {
        let user = makeEntry(kind: .userMessage, text: "Tell me a joke")
        tree.append(entry: user, parentId: nil)

        let assistant1 = makeEntry(kind: .assistantText, text: "Why did the chicken cross the road?")
        let a1Id = tree.append(entry: assistant1, parentId: nil)

        // Add a sibling (retry)
        let assistant2 = makeEntry(kind: .assistantText, text: "Knock knock!")
        tree.addSibling(entry: assistant2, siblingOf: a1Id)

        // The user node should now have 2 children
        let branchInfo = tree.branchCount(for: a1Id)
        XCTAssertEqual(branchInfo.total, 2, "Should have 2 branches after adding sibling")
        XCTAssertEqual(branchInfo.current, 1, "Original should be branch 1")
    }

    // MARK: - testSwitchBranch

    func testSwitchBranch() {
        let user = makeEntry(kind: .userMessage, text: "Hello")
        let userId = tree.append(entry: user, parentId: nil)

        let a1 = makeEntry(kind: .assistantText, text: "Response A")
        let a1Id = tree.append(entry: a1, parentId: nil)

        let a2 = makeEntry(kind: .assistantText, text: "Response B")
        tree.addSibling(entry: a2, siblingOf: a1Id)

        // Active path should show the latest sibling (Response B) since addSibling sets activeChildIndex to latest
        var path = tree.activePath()
        XCTAssertEqual(path.last?.entry.text, "Response B")

        // Switch back to first branch
        tree.switchBranch(nodeId: userId, childIndex: 0)

        path = tree.activePath()
        XCTAssertEqual(path.last?.entry.text, "Response A")
    }

    // MARK: - testRollback

    func testRollback() {
        // Append 5 entries
        let entries = (1...5).map { makeEntry(kind: $0 % 2 == 1 ? .userMessage : .assistantText, text: "Entry \($0)") }
        var ids: [UUID] = []
        for entry in entries {
            let id = tree.append(entry: entry, parentId: nil)
            ids.append(id)
        }

        XCTAssertEqual(tree.activePath().count, 5)

        // Rollback to the 3rd entry (index 2)
        tree.rollbackTo(nodeId: ids[2])

        let path = tree.activePath()
        XCTAssertEqual(path.count, 3, "After rollback, only 3 entries should be in active path")
        XCTAssertEqual(path.last?.entry.text, "Entry 3")
    }

    // MARK: - testBuildMessageHistory

    func testBuildMessageHistory() {
        let user1 = makeEntry(kind: .userMessage, text: "What is Swift?")
        tree.append(entry: user1, parentId: nil)

        let assistant1 = makeEntry(kind: .assistantText, text: "Swift is a programming language.")
        tree.append(entry: assistant1, parentId: nil)

        let user2 = makeEntry(kind: .userMessage, text: "Tell me more")
        tree.append(entry: user2, parentId: nil)

        let history = tree.buildMessageHistory()
        XCTAssertEqual(history.count, 3)

        // First message should be user
        XCTAssertEqual(history[0]["role"] as? String, "user")
        XCTAssertEqual(history[0]["content"] as? String, "What is Swift?")

        // Second message should be assistant
        XCTAssertEqual(history[1]["role"] as? String, "assistant")

        // Third message should be user
        XCTAssertEqual(history[2]["role"] as? String, "user")
        XCTAssertEqual(history[2]["content"] as? String, "Tell me more")
    }

    // MARK: - testClear

    func testClear() {
        let e1 = makeEntry(kind: .userMessage, text: "Hello")
        let e2 = makeEntry(kind: .assistantText, text: "Hi")
        tree.append(entry: e1, parentId: nil)
        tree.append(entry: e2, parentId: nil)

        XCTAssertEqual(tree.activePath().count, 2)
        XCTAssertNotNil(tree.rootId)

        tree.clear()

        XCTAssertEqual(tree.activePath().count, 0)
        XCTAssertNil(tree.rootId)
        XCTAssertTrue(tree.nodes.isEmpty)
    }

    // MARK: - Re-parenting on empty node removal

    func testRemovingEmptyNodeReparentsChildren() {
        // Simulate: user message → empty assistant text → tool call child
        let userEntry = makeEntry(kind: .userMessage, text: "Hello")
        let userId = tree.append(entry: userEntry, parentId: nil)

        let emptyText = ChatEntry(kind: .assistantText, text: "")
        let emptyId = tree.append(entry: emptyText, parentId: nil)

        let toolEntry = ChatEntry(kind: .toolCall, text: "", toolName: "read_file", toolInput: "test.swift")
        let toolId = tree.append(entry: toolEntry, parentId: nil) // chains after emptyId

        // Verify tool call is child of emptyText
        XCTAssertEqual(tree.nodes[emptyId]?.children, [toolId])
        XCTAssertEqual(tree.activePath().count, 3) // user → empty → tool

        // Simulate the re-parenting removal (same logic as ConversationManager+AgentLoop)
        let orphanedChildren = tree.nodes[emptyId]?.children ?? []
        let grandparentId = tree.nodes[emptyId]?.parentId
        for childId in orphanedChildren {
            if var child = tree.nodes[childId] {
                child.parentId = grandparentId
                tree.nodes[childId] = child
            }
        }
        if let parentId = grandparentId, var parent = tree.nodes[parentId] {
            if let idx = parent.children.firstIndex(of: emptyId) {
                parent.children.replaceSubrange(idx...idx, with: orphanedChildren)
            }
            parent.activeChildIndex = max(0, parent.children.count - 1)
            tree.nodes[parentId] = parent
        }
        tree.nodes.removeValue(forKey: emptyId)

        // Tool call should now be visible in active path, re-parented under user message
        let path = tree.activePath()
        XCTAssertEqual(path.count, 2, "Should have user message and tool call")
        XCTAssertEqual(path[0].entry.kind, .userMessage)
        XCTAssertEqual(path[1].entry.kind, .toolCall)
        XCTAssertEqual(tree.nodes[toolId]?.parentId, userId)
    }
}
