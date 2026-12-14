import ViewInspector
import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class AmbientAdvisorViewTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var telemetry: AmbientAdvisorTelemetry!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "AmbientAdvisorViewTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
        telemetry = AmbientAdvisorTelemetry(defaults: defaults)
        AmbientAdvisorSettings.setEnabled(true, defaults: defaults)
    }

    override func tearDown() async throws {
        telemetry = nil
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    func testLayerRendersSingleTipWithActionAndDismiss() throws {
        let controller = makeController()
        controller.evaluate(signals: [signal(id: "tip.one", confidence: 0.95)], agentIsProcessing: false, now: fixedNow)

        let view = AmbientAdvisorLayer(controller: controller, onAction: { _ in })
        let inspected = try view.inspect()

        XCTAssertEqual(inspected.findAll(AmbientAdvisorTipView.self).count, 1)
        XCTAssertNoThrow(try inspected.find(viewWithAccessibilityIdentifier: "AmbientAdvisor.Tip"))
        XCTAssertNoThrow(try inspected.find(viewWithAccessibilityIdentifier: "AmbientAdvisor.Action"))
        XCTAssertNoThrow(try inspected.find(viewWithAccessibilityIdentifier: "AmbientAdvisor.Dismiss"))
    }

    func testControllerCooldownSuppressesSecondTipAfterDismissal() {
        let controller = makeController()
        controller.evaluate(signals: [signal(id: "tip.one", confidence: 0.95)], agentIsProcessing: false, now: fixedNow)
        XCTAssertEqual(controller.currentTip?.id, "tip.one")

        controller.dismissCurrentTip(now: fixedNow)
        controller.evaluate(
            signals: [signal(id: "tip.two", confidence: 0.99)],
            agentIsProcessing: false,
            now: fixedNow.addingTimeInterval(10)
        )

        XCTAssertNil(controller.currentTip)
        XCTAssertEqual(telemetry.snapshot.shownCount, 1)
        XCTAssertEqual(telemetry.snapshot.dismissedCount, 1)
    }

    func testAcceptInvokesActionAndRecordsMetric() {
        let controller = makeController()
        controller.evaluate(signals: [signal(id: "tip.one", confidence: 0.95)], agentIsProcessing: false, now: fixedNow)

        var action: AmbientAdvisorTipAction?
        controller.acceptCurrentTip(perform: { action = $0 }, now: fixedNow)

        XCTAssertEqual(action, .openContextWorkbench)
        XCTAssertNil(controller.currentTip)
        XCTAssertEqual(telemetry.snapshot.acceptedCount, 1)
    }

    private var fixedNow: Date {
        Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func makeController() -> AmbientAdvisorController {
        AmbientAdvisorController(
            defaults: defaults,
            config: AmbientAdvisorConfig(cooldownSeconds: 60, userActivityQuietPeriodSeconds: 5),
            telemetry: telemetry
        )
    }

    private func signal(id: String, confidence: Double) -> AmbientAdvisorSignal {
        AmbientAdvisorSignal(
            id: id,
            title: "Refresh project context",
            message: "Directory context has drifted.",
            actionTitle: "Review Context",
            action: .openContextWorkbench,
            source: "Project context readiness",
            confidence: confidence,
            priority: 90
        )
    }
}
