import XCTest
@testable import BurinApp

@MainActor
final class SystemIntegrationURLRouterTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        SystemIntegrationActionHandler.shared.unregister()
        _ = SystemIntegrationActionQueue.shared.drain()
    }

    override func tearDown() async throws {
        SystemIntegrationActionHandler.shared.unregister()
        _ = SystemIntegrationActionQueue.shared.drain()
        try await super.tearDown()
    }

    func testOpenProjectURLParsesPath() throws {
        let url = try XCTUnwrap(URL(string: "burin://open?path=%2Ftmp%2Fdemo"))

        XCTAssertEqual(SystemIntegrationURLRouter.action(for: url), .openProject(path: "/tmp/demo"))
    }

    /// The editor extension's test sends the same link for the same folder.
    func testTheEditorExtensionsLinkOpensItsFolder() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("editor-extension/test/open-native-link.json")
        let example = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
        let url = try XCTUnwrap(example["link"].flatMap(URL.init(string:)))

        XCTAssertEqual(SystemIntegrationURLRouter.action(for: url), .openProject(path: try XCTUnwrap(example["folder"])))
    }

    func testOpenFileURLParsesPathAndProject() throws {
        let url = try XCTUnwrap(
            URL(string: "burin://file?path=%2FUsers%2Fdemo%2Fproject%2Fmain.swift&project=%2FUsers%2Fdemo%2Fproject")
        )

        XCTAssertEqual(
            SystemIntegrationURLRouter.action(for: url),
            .openFile(path: "/Users/demo/project/main.swift", projectPath: "/Users/demo/project")
        )
    }

    func testTaskURLParsesPromptAndProject() throws {
        let url = try XCTUnwrap(
            URL(string: "burin://task?prompt=Run%20tests&project=%2Ftmp%2Fdemo")
        )

        XCTAssertEqual(
            SystemIntegrationURLRouter.action(for: url),
            .runAgentTask(prompt: "Run tests", projectPath: "/tmp/demo")
        )
    }

    func testConversationURLParsesIDAndProject() throws {
        let id = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let url = try XCTUnwrap(
            URL(string: "burin://conversation/\(id.uuidString)?project=%2Ftmp%2Fdemo")
        )

        XCTAssertEqual(
            SystemIntegrationURLRouter.action(for: url),
            .openConversation(id: id, projectPath: "/tmp/demo")
        )
    }

    func testDemoURLParsesStartDemo() throws {
        let url = try XCTUnwrap(URL(string: "burin://demo"))

        XCTAssertEqual(SystemIntegrationURLRouter.action(for: url), .startDemo)
    }

    func testDispatcherQueuesActionsWhenNoHandlerIsRegistered() {
        SystemIntegrationActionDispatcher.dispatch(
            .runAgentTask(prompt: "Explain this", projectPath: nil),
            activateApp: false
        )

        XCTAssertEqual(
            SystemIntegrationActionQueue.shared.drain(),
            [.runAgentTask(prompt: "Explain this", projectPath: nil)]
        )
    }

    func testDispatcherUsesRegisteredHandler() {
        var handled: [SystemIntegrationAction] = []
        SystemIntegrationActionHandler.shared.register { action in
            handled.append(action)
        }

        SystemIntegrationActionDispatcher.dispatch(
            .openProject(path: "/tmp/demo"),
            activateApp: false
        )

        XCTAssertEqual(handled, [.openProject(path: "/tmp/demo")])
        XCTAssertTrue(SystemIntegrationActionQueue.shared.drain().isEmpty)
    }
}
