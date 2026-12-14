import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

/// The IDE must tell the agent which connected services it has.
///
/// A service could be installed, credentialed and healthy and the macOS IDE's
/// agent would still never receive its tools: `ConversationManager` registers
/// its own `host.runtime.pipeline_input` callback, that callback carried no
/// `connected_services` key, and `assistant-workspace.harn` therefore resolved
/// the admitted list to `[]` on every IDE turn (bc#6294).
///
/// This drives the manager's real registration through the real host seam and
/// asserts on the payload the Harn VM receives, rather than on the payload
/// builder in isolation — the builder was never the thing that had to change.
@MainActor
final class ConversationConnectedServicesPayloadTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ConversationConnectedServicesPayloadTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    func testTheIDECallbackDeliversConnectedServicesThroughTheHostSeam() async throws {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-ide-connected-services-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: projectRoot) }

        let manager = ConversationManager(defaults: defaults)
        let registry = HostCallbackRegistry()
        manager.registerHostCallbacks(registry, env: IDEAgentEnvironment(from: manager))

        let context = AgentContext(projectRoot: projectRoot.path, task: "connector task")
        context.hostCallbacks = registry
        let delegate = MinimalAgentDelegate()
        let server = HarnHostServer(
            context: context,
            environment: MinimalAgentEnvironment(projectRoot: projectRoot.path),
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )

        let delivered = try await server.dispatchHostCall(
            capability: "runtime",
            operation: "pipeline_input",
            params: [:]
        )

        let payload = try XCTUnwrap(delivered as? [String: Any], "pipeline input must be an object")
        let connectedServices = try XCTUnwrap(
            payload["connected_services"] as? [String: Any],
            "the IDE's pipeline input must carry connected_services"
        )
        XCTAssertNotNil(
            connectedServices["enabled"] as? [Any],
            "connected_services must carry the admitted list the agent gates its tools on"
        )
    }
}
