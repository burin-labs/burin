import UserNotifications
import XCTest
@testable import BurinApp
@testable import BurinCore
import AcceptanceSupport

/// Does the IDE's workflow-notification path honor the notification settings the
/// user actually chose (bc#6351)? Both halves of the path live here: the poster
/// (`NotificationManager.addWorkflowNotification`) and the foreground
/// presentation callback's policy (`NotificationPresentation`), because they
/// share one owner — `NotificationSettings.shouldNotify` — and must not drift.
@MainActor
final class NotificationSettingsGatingTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var manager: NotificationManager!
    private var deliverer: MockLocalNotificationDeliverer!
    private var tempDir: String!
    private var configPath: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "NotificationSettingsGatingTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
        deliverer = MockLocalNotificationDeliverer()
        tempDir = NSTemporaryDirectory() + "NotificationSettingsGatingTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        configPath = (tempDir as NSString).appendingPathComponent("config.json")
        manager = NotificationManager(
            defaults: defaults,
            localNotificationDeliverer: deliverer,
            settingsPath: configPath
        )
    }

    override func tearDown() async throws {
        manager = nil
        deliverer = nil
        defaults = nil
        try? FileManager.default.removeItem(atPath: tempDir)
        tempDir = nil
        configPath = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    private func writeSettings(_ mutate: (inout NotificationSettings) -> Void) {
        do {
            try NotificationSettings.update(path: configPath, mutate)
        } catch {
            XCTFail("Failed to write notification settings: \(error)")
        }
    }

    func testWorkflowNotificationsCoverStateKindsAndLocalPayloadLinks() {
        writeSettings { $0.enabled = true }
        let payloads = Self.payloadPerKind()

        for payload in payloads {
            manager.addWorkflowNotification(payload, isActive: false)
        }

        XCTAssertEqual(manager.notifications.count, WorkflowNotificationKind.allCases.count)
        XCTAssertEqual(deliverer.deliveries.count, WorkflowNotificationKind.allCases.count)
        XCTAssertTrue(manager.notifications.contains(where: { $0.workflowPayload?.kind == .completed }))
        XCTAssertTrue(manager.notifications.contains(where: { $0.workflowPayload?.kind == .failed }))
        XCTAssertTrue(manager.notifications.contains(where: { $0.workflowPayload?.kind == .authNeeded }))
        XCTAssertTrue(manager.notifications.contains(where: { $0.workflowPayload?.kind == .approvalNeeded }))
        XCTAssertTrue(manager.notifications.contains(where: { $0.workflowPayload?.kind == .dlq }))
        XCTAssertTrue(manager.notifications.contains(where: { $0.workflowPayload?.kind == .catchup }))

        let dlqDelivery = deliverer.deliveries.first {
            $0.userInfo["workflow_notification_kind"] == WorkflowNotificationKind.dlq.rawValue
        }
        XCTAssertEqual(dlqDelivery?.userInfo["workflow_id"], "workflow-1")
        XCTAssertEqual(dlqDelivery?.userInfo["trigger_id"], "trigger-1")
        XCTAssertEqual(dlqDelivery?.userInfo["event_id"], "event-1")
        XCTAssertEqual(dlqDelivery?.userInfo["transcript_id"], "transcript-1")
        XCTAssertEqual(dlqDelivery?.userInfo["resource_url"], "https://example.test/resource")
        XCTAssertEqual(dlqDelivery?.userInfo["required_action"], "Act on Dead-lettered")
    }

    private static func payloadPerKind() -> [WorkflowNotificationPayload] {
        WorkflowNotificationKind.allCases.map { kind in
            WorkflowNotificationPayload(
                id: "workflow-\(kind.rawValue)",
                kind: kind,
                title: kind.label,
                detail: "detail",
                workflowID: "workflow-1",
                triggerID: "trigger-1",
                eventID: "event-1",
                transcriptID: "transcript-1",
                resourceURL: "https://example.test/resource",
                requiredAction: "Act on \(kind.label)",
                occurredAt: Date(timeIntervalSince1970: 1),
                allowsReplay: kind == .dlq || kind == .catchup,
                allowsDrop: kind == .dlq
            )
        }
    }

    private static func payload(_ kind: WorkflowNotificationKind) -> WorkflowNotificationPayload {
        payloadPerKind().first { $0.kind == kind }!
    }

    // MARK: - Workflow-notification gating (bc#6351)

    /// The defect: a workflow toast fired with the master switch off. The
    /// in-app notification-center row is deliberately NOT gated — turning
    /// desktop toasts off must not erase the IDE's own history.
    func testWorkflowNotificationSuppressedWhenNotificationsDisabled() {
        // Default config (no file) -> master off.
        manager.addWorkflowNotification(Self.payload(.dlq), isActive: false)

        XCTAssertTrue(deliverer.deliveries.isEmpty)
        XCTAssertEqual(manager.notifications.count, 1, "the in-app row must survive a toast opt-out")
    }

    func testWorkflowNotificationSuppressedWhenDesktopChannelOff() {
        writeSettings {
            $0.enabled = true
            $0.channels.desktop = false
        }
        manager.addWorkflowNotification(Self.payload(.dlq), isActive: false)

        XCTAssertTrue(deliverer.deliveries.isEmpty)
        XCTAssertEqual(manager.notifications.count, 1)
    }

    func testWorkflowNotificationSuppressedWhenItsEventToggleIsOff() {
        // DLQ maps onto `.failed`; completed maps onto `.turnComplete`, so only
        // the DLQ toast is suppressed by this toggle.
        writeSettings {
            $0.enabled = true
            $0.events.failed = false
        }
        manager.addWorkflowNotification(Self.payload(.dlq), isActive: false)
        XCTAssertTrue(deliverer.deliveries.isEmpty)

        manager.addWorkflowNotification(Self.payload(.completed), isActive: false)
        XCTAssertEqual(deliverer.deliveries.count, 1)
    }

    func testWorkflowSoundChannelIsIndependentOfTheBanner() {
        writeSettings {
            $0.enabled = true
            $0.channels.sound = false
        }
        manager.addWorkflowNotification(Self.payload(.dlq), isActive: false)
        XCTAssertEqual(deliverer.deliveries.count, 1, "a silent toast is still a toast")
        XCTAssertEqual(deliverer.deliveries.first?.playsSound, false)

        writeSettings { $0.channels.sound = true }
        manager.addWorkflowNotification(Self.payload(.completed), isActive: false)
        XCTAssertEqual(deliverer.deliveries.count, 2)
        XCTAssertEqual(deliverer.deliveries.last?.playsSound, true)
    }

    func testWorkflowFocusGateSuppressesRunOutcomesButNotNeedsInput() {
        // `onlyWhenUnfocused` defaults on: a finished run must not banner over a
        // focused window, but an approval the workflow is parked on must.
        writeSettings { $0.enabled = true }

        manager.addWorkflowNotification(Self.payload(.completed), isActive: true)
        XCTAssertTrue(deliverer.deliveries.isEmpty)
        manager.addWorkflowNotification(Self.payload(.dlq), isActive: true)
        XCTAssertTrue(deliverer.deliveries.isEmpty)

        manager.addWorkflowNotification(Self.payload(.approvalNeeded), isActive: true)
        XCTAssertEqual(deliverer.deliveries.count, 1)
        XCTAssertEqual(deliverer.deliveries.first?.urgency, .attention)
        manager.addWorkflowNotification(Self.payload(.handoff), isActive: true)
        XCTAssertEqual(deliverer.deliveries.count, 2)
    }

    // MARK: - Foreground presentation policy (bc#6351)

    private func presentation(
        event: NotificationEvent?,
        isActive: Bool = true
    ) -> NotificationPresentation {
        NotificationPresentation.decide(
            settings: NotificationSettings.load(path: configPath),
            event: event,
            isActive: isActive
        )
    }

    /// The defect: `willPresent` returned `[.banner, .sound]` unconditionally.
    func testForegroundPresentationSuppressedWhenNotificationsDisabled() {
        // Default config (no file) -> master off.
        let decision = presentation(event: .needsInput)
        XCTAssertEqual(decision, .suppressed)
        XCTAssertTrue(decision.presentationOptions.isEmpty)
    }

    func testForegroundPresentationBannersWhenEnabled() {
        writeSettings { $0.enabled = true }
        let decision = presentation(event: .needsInput)
        XCTAssertEqual(decision, NotificationPresentation(banner: true, sound: true))
        XCTAssertEqual(decision.presentationOptions, [.banner, .sound])
    }

    func testForegroundPresentationDropsSoundButKeepsBanner() {
        writeSettings {
            $0.enabled = true
            $0.channels.sound = false
        }
        let decision = presentation(event: .needsInput)
        XCTAssertEqual(decision, NotificationPresentation(banner: true, sound: false))
        XCTAssertEqual(decision.presentationOptions, [.banner])
    }

    func testForegroundPresentationSuppressedWhenDesktopChannelOff() {
        writeSettings {
            $0.enabled = true
            $0.channels.desktop = false
        }
        XCTAssertEqual(presentation(event: .needsInput), .suppressed)
    }

    func testForegroundPresentationAppliesTheFocusGatePerEvent() {
        writeSettings { $0.enabled = true }
        // `willPresent` only fires while Burin is frontmost, so `isActive: true`
        // is the real call shape.
        XCTAssertEqual(presentation(event: .turnComplete), .suppressed)
        XCTAssertEqual(presentation(event: .failed), .suppressed)
        XCTAssertEqual(presentation(event: .needsInput).banner, true)

        writeSettings { $0.onlyWhenUnfocused = false }
        XCTAssertEqual(presentation(event: .turnComplete).banner, true)
    }

    func testForegroundPresentationOfAnUntaggedNotificationKeepsTheGlobalGates() {
        // No event tag (posted outside NotificationManager): keep the master and
        // channel gates, skip the per-event/focus gates rather than inventing a
        // suppression from missing data.
        XCTAssertEqual(presentation(event: nil), .suppressed)

        writeSettings { $0.enabled = true }
        XCTAssertEqual(presentation(event: nil), NotificationPresentation(banner: true, sound: true))
    }

    func testForegroundPresentationReadsTheEventTagStampedOnDelivery() {
        writeSettings { $0.enabled = true }
        manager.addWorkflowNotification(Self.payload(.approvalNeeded), isActive: false)
        let userInfo = deliverer.deliveries.first?.userInfo ?? [:]
        XCTAssertEqual(userInfo["notification_event"], NotificationEvent.needsInput.rawValue)

        // The tag is what lets the foreground callback exempt needs-input.
        XCTAssertEqual(
            NotificationPresentation.decide(
                settings: NotificationSettings.load(path: configPath),
                userInfo: userInfo,
                isActive: true
            ),
            NotificationPresentation(banner: true, sound: true)
        )
    }

    func testWorkflowKindsMapOntoTheSharedNotificationEvents() {
        XCTAssertEqual(WorkflowNotificationKind.completed.notificationEvent, .turnComplete)
        XCTAssertEqual(WorkflowNotificationKind.resumed.notificationEvent, .turnComplete)
        XCTAssertEqual(WorkflowNotificationKind.failed.notificationEvent, .failed)
        XCTAssertEqual(WorkflowNotificationKind.dlq.notificationEvent, .failed)
        XCTAssertEqual(WorkflowNotificationKind.catchup.notificationEvent, .failed)
        XCTAssertEqual(WorkflowNotificationKind.authNeeded.notificationEvent, .needsInput)
        XCTAssertEqual(WorkflowNotificationKind.approvalNeeded.notificationEvent, .needsInput)
        XCTAssertEqual(WorkflowNotificationKind.handoff.notificationEvent, .needsInput)
    }
}
