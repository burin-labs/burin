import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class DashboardWidgetRuntimeTests: XCTestCase {
    func testActivationRequiresVisibleHome() {
        let runtime = DashboardWidgetRuntime(policy: DashboardWidgetRuntimePolicy(maxActiveWidgetInstances: 1))
        let controller = makeController(runtime: runtime, instanceID: "one")

        controller.requestActivation()

        XCTAssertFalse(controller.isWebViewMounted)
        XCTAssertEqual(controller.state, .unloaded)
        XCTAssertEqual(runtime.diagnostics.activeWidgetCount, 0)
    }

    func testActivatingSecondWidgetEvictsOldestRuntime() {
        let runtime = DashboardWidgetRuntime(policy: DashboardWidgetRuntimePolicy(maxActiveWidgetInstances: 1))
        runtime.setHomeVisible(true)
        let first = makeController(runtime: runtime, instanceID: "one", widgetID: "alpha")
        let second = makeController(runtime: runtime, instanceID: "two", widgetID: "beta")

        first.requestActivation()
        first.markActive()
        second.requestActivation()

        XCTAssertFalse(first.isWebViewMounted)
        XCTAssertEqual(first.state, .suspended)
        XCTAssertTrue(second.isWebViewMounted)
        XCTAssertEqual(second.state, .loading)
        XCTAssertEqual(runtime.diagnostics.activeWidgetCount, 1)
        XCTAssertEqual(runtime.diagnostics.entries.first { $0.id == "two" }?.state, .loading)
    }

    func testHidingWidgetPanelSnapshotsMountedWidget() {
        let runtime = DashboardWidgetRuntime(policy: DashboardWidgetRuntimePolicy(maxActiveWidgetInstances: 1))
        runtime.setHomeVisible(true)
        let controller = makeController(runtime: runtime, instanceID: "one")
        controller.requestActivation()
        controller.markActive()

        runtime.setWidgetPanelVisible(false)

        XCTAssertFalse(controller.isWebViewMounted)
        XCTAssertEqual(controller.state, .snapshot)
        XCTAssertEqual(runtime.diagnostics.activeWidgetCount, 0)
        XCTAssertEqual(runtime.diagnostics.entries.first?.state, .snapshot)
    }

    func testClosingHomeUnloadsRegisteredWidgets() {
        let runtime = DashboardWidgetRuntime(policy: DashboardWidgetRuntimePolicy(maxActiveWidgetInstances: 2))
        runtime.setHomeVisible(true)
        let first = makeController(runtime: runtime, instanceID: "one", widgetID: "alpha")
        let second = makeController(runtime: runtime, instanceID: "two", widgetID: "beta")
        first.requestActivation()
        second.requestActivation()
        first.markActive()
        second.markActive()

        runtime.setHomeVisible(false)

        XCTAssertFalse(first.isWebViewMounted)
        XCTAssertFalse(second.isWebViewMounted)
        XCTAssertEqual(first.state, .unloaded)
        XCTAssertEqual(second.state, .unloaded)
        XCTAssertFalse(runtime.diagnostics.isHomeVisible)
        XCTAssertEqual(runtime.diagnostics.activeWidgetCount, 0)
        XCTAssertTrue(runtime.diagnostics.entries.allSatisfy { $0.state == .unloaded })
    }

    private func makeController(
        runtime: DashboardWidgetRuntime,
        instanceID: String,
        widgetID: String = "demo"
    ) -> DashboardWidgetController {
        DashboardWidgetController(
            manifest: DashboardWidgetRuntimeTests.makeManifest(widgetID: widgetID),
            bundleRoot: nil,
            bridge: RuntimeRecordingBridge(),
            runtime: runtime,
            instanceID: instanceID
        )
    }

    private static func makeManifest(widgetID: String) -> DashboardWidgetManifest {
        DashboardWidgetManifest(
            widgetID: widgetID,
            version: "1.0.0",
            title: "Demo \(widgetID)",
            summary: "summary",
            fallback: DashboardWidgetFallback(plainText: "fallback"),
            provenance: DashboardProvenance(source: .agent),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            source: .inlineHTML("<p>hi</p>"),
            capabilities: [.hostBridge],
            hostActions: [DashboardWidgetHostAction(name: "host.echo", summary: "Echo")],
            contentHash: "abc"
        )
    }
}

private struct RuntimeRecordingBridge: DashboardWidgetHostBridge {
    func handle(
        request _: DashboardWidgetBridgeRequest,
        action _: DashboardWidgetHostAction,
        manifest _: DashboardWidgetManifest
    ) async -> Result<BurinCore.JSONValue?, DashboardWidgetBridgeError> {
        .success(Optional<BurinCore.JSONValue>.none)
    }
}
