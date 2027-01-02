import UserNotifications
import XCTest
@testable import BurinApp
@testable import BurinCore
import AcceptanceSupport

/// Records the context handed to the summarizer so tests can assert the
/// enriched `detail` (pending question / last message) actually reaches it, and
/// returns a canned headline + urgency to drive the delivery mapping.
@MainActor
private final class RecordingSummarizer {
    struct Call: Equatable {
        let event: NotificationEvent
        let sessionTitle: String
        let detail: String
        let model: String
        let sessionRoute: SessionTitleService.SessionRoute?
    }

    private(set) var calls: [Call] = []
    var stubbed: NotificationSummaryOutcome?

    init(stubbed: NotificationSummaryOutcome?) {
        self.stubbed = stubbed
    }

    func summarize(
        event: NotificationEvent,
        projectRoot: String,
        sessionTitle: String,
        detail: String,
        model: String,
        sessionRoute: SessionTitleService.SessionRoute?
    ) async -> NotificationSummaryOutcome? {
        calls.append(Call(
            event: event, sessionTitle: sessionTitle, detail: detail, model: model, sessionRoute: sessionRoute
        ))
        return stubbed
    }
}

@MainActor
final class NotificationManagerTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var manager: NotificationManager!
    private var deliverer: MockLocalNotificationDeliverer!
    private var tempDir: String!
    private var configPath: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "NotificationManagerTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
        deliverer = MockLocalNotificationDeliverer()
        tempDir = NSTemporaryDirectory() + "NotificationManagerTests-\(UUID().uuidString)"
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

    func testAddNotification() {
        manager.clearAll()

        manager.addNotification(.info("Test notification"))
        XCTAssertEqual(manager.notifications.count, 1)
        XCTAssertEqual(manager.notifications.first?.message, "Test notification")
        XCTAssertEqual(manager.notifications.first?.kind, .info)
        XCTAssertFalse(manager.notifications.first?.isRead ?? true)
    }

    func testUnreadCount() {
        manager.clearAll()

        manager.addNotification(.info("One"))
        manager.addNotification(.warning("Two"))
        manager.addNotification(.error("Three"))

        XCTAssertEqual(manager.unreadCount, 3)
    }

    func testMarkAllRead() {
        manager.clearAll()

        manager.addNotification(.info("One"))
        manager.addNotification(.warning("Two"))
        manager.markAllRead()

        XCTAssertEqual(manager.unreadCount, 0)
    }

    func testMarkSingleRead() {
        manager.clearAll()

        manager.addNotification(.info("One"))
        manager.addNotification(.warning("Two"))

        let firstId = manager.notifications.first!.id
        manager.markRead(id: firstId)

        XCTAssertEqual(manager.unreadCount, 1)
    }

    func testDismiss() {
        manager.clearAll()

        manager.addNotification(.info("To be dismissed"))
        let id = manager.notifications.first!.id

        manager.dismiss(id: id)
        XCTAssertEqual(manager.notifications.count, 0)
    }

    func testHasErrors() {
        manager.clearAll()

        manager.addNotification(.info("Info"))
        XCTAssertFalse(manager.hasErrors)

        manager.addNotification(.error("Error!"))
        XCTAssertTrue(manager.hasErrors)
    }

    func testClearAll() {
        manager.clearAll()

        manager.addNotification(.info("One"))
        manager.addNotification(.error("Two"))
        manager.clearAll()

        XCTAssertTrue(manager.notifications.isEmpty)
    }

    func testClearReadRemovesOnlyReadNotifications() {
        manager.clearAll()

        manager.addNotification(.info("Read"))
        manager.addNotification(.error("Unread"))
        let readId = manager.notifications.last!.id
        manager.markRead(id: readId)

        manager.clearRead()

        XCTAssertEqual(manager.notifications.count, 1)
        XCTAssertEqual(manager.notifications.first?.message, "Unread")
        XCTAssertEqual(manager.unreadCount, 1)
    }

    func testNotificationKindProperties() {
        let error = AppNotification.error("test", detail: "detail")
        XCTAssertEqual(error.kind, .error)
        XCTAssertEqual(error.message, "test")
        XCTAssertEqual(error.detail, "detail")

        let warning = AppNotification.warning("warn")
        XCTAssertEqual(warning.kind, .warning)

        let success = AppNotification.success("ok")
        XCTAssertEqual(success.kind, .success)
    }

    func testMaxNotificationsLimit() {
        manager.clearAll()

        for i in 0..<150 {
            manager.addNotification(.info("Notification \(i)"))
        }

        XCTAssertLessThanOrEqual(manager.notifications.count, 100)
    }

    func testAgentFinishSoundPreferenceDefaultsToDisabled() {
        // No config on disk -> master disabled -> no finish sound.
        XCTAssertFalse(manager.shouldPlayAgentFinishSound)
    }

    func testAgentFinishSoundPreferenceReadsSharedConfig() {
        // Sound channel is on by default but gated by the master switch.
        writeSettings { $0.enabled = true }
        XCTAssertTrue(manager.shouldPlayAgentFinishSound)

        writeSettings { $0.channels.sound = false }
        XCTAssertFalse(manager.shouldPlayAgentFinishSound)
    }

    // MARK: - Turn-outcome gating

    func testTurnCompleteSuppressedWhenActiveAndFocusGateOn() {
        writeSettings { $0.enabled = true }
        manager.notifyAgentOutcome(
            outcome: .completed,
            isActive: true,
            title: "Burin agent finished",
            body: "demo",
            userInfo: [:]
        )
        XCTAssertTrue(deliverer.deliveries.isEmpty)
    }

    func testTurnCompleteFiresWhenInBackground() {
        writeSettings { $0.enabled = true }
        manager.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "Burin agent finished",
            body: "demo",
            userInfo: ["workflow_notification_id": "abc"]
        )
        XCTAssertEqual(deliverer.deliveries.count, 1)
        XCTAssertEqual(deliverer.deliveries.first?.title, "Burin agent finished")
    }

    func testCancelledOutcomeNeverNotifies() {
        writeSettings { $0.enabled = true }
        manager.notifyAgentOutcome(
            outcome: .cancelled,
            isActive: false,
            title: "x",
            body: "y",
            userInfo: [:]
        )
        XCTAssertTrue(deliverer.deliveries.isEmpty)
    }

    func testTurnCompleteSuppressedWhenNotificationsDisabled() {
        // Default config (no file) -> master off.
        manager.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "x",
            body: "y",
            userInfo: [:]
        )
        XCTAssertTrue(deliverer.deliveries.isEmpty)
    }

    // MARK: - minTurnSeconds floor

    func testSubThresholdTurnSuppressedByMinTurnFloor() {
        writeSettings {
            $0.enabled = true
            $0.minTurnSeconds = 10
        }
        // A 5s turn is below the 10s floor -> suppressed even in the background.
        manager.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "Burin agent finished",
            body: "demo",
            elapsedSeconds: 5,
            userInfo: [:]
        )
        XCTAssertTrue(deliverer.deliveries.isEmpty)
    }

    func testAboveThresholdTurnDeliversPastMinTurnFloor() {
        writeSettings {
            $0.enabled = true
            $0.minTurnSeconds = 10
        }
        // A 30s turn clears the 10s floor -> delivered.
        manager.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "Burin agent finished",
            body: "demo",
            elapsedSeconds: 30,
            userInfo: ["workflow_notification_id": "long-turn"]
        )
        XCTAssertEqual(deliverer.deliveries.count, 1)
    }

    func testUnknownDurationNeverSuppressedByMinTurnFloor() {
        writeSettings {
            $0.enabled = true
            $0.minTurnSeconds = 10
        }
        // `nil` elapsed means the duration is unknown -> notify, don't suppress.
        manager.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "Burin agent finished",
            body: "demo",
            elapsedSeconds: nil,
            userInfo: ["workflow_notification_id": "unknown-turn"]
        )
        XCTAssertEqual(deliverer.deliveries.count, 1)
    }

    // MARK: - Needs-input gating

    func testNeedsInputDeliversWhenEnabled() {
        writeSettings { $0.enabled = true }
        manager.notifyNeedsInput(
            title: "Waiting for your input",
            body: "my-project",
            userInfo: ["workflow_notification_id": "req-1"]
        )
        XCTAssertEqual(deliverer.deliveries.count, 1)
        XCTAssertEqual(deliverer.deliveries.first?.title, "Waiting for your input")
        XCTAssertEqual(deliverer.deliveries.first?.body, "my-project")
    }

    func testNeedsInputSuppressedWhenEventDisabled() {
        writeSettings {
            $0.enabled = true
            $0.events.needsInput = false
        }
        manager.notifyNeedsInput(
            title: "Waiting for your input",
            body: "my-project",
            userInfo: [:]
        )
        XCTAssertTrue(deliverer.deliveries.isEmpty)
    }

    func testNeedsInputSuppressedWhenNotificationsDisabled() {
        manager.notifyNeedsInput(
            title: "Waiting for your input",
            body: "my-project",
            userInfo: [:]
        )
        XCTAssertTrue(deliverer.deliveries.isEmpty)
    }

    // MARK: - Optional LLM summary (PR3)

    func testSummarizeReturnsNilForEmptyProjectRoot() async {
        // No project root -> no pipeline invocation, graceful degradation to nil.
        let headline = await NotificationSummaryService.summarize(
            event: .turnComplete,
            projectRoot: "",
            sessionTitle: "session",
            detail: "did some work",
            model: "auto"
        )
        XCTAssertNil(headline)
    }

    func testSummaryEnabledFallsBackToPlainBodyWhenNoProjectRoot() async {
        // Summary on, but the userInfo carries no project_root -> the summarize
        // call returns nil and the toast delivers the plain body (never dropped).
        writeSettings {
            $0.enabled = true
            $0.summary.enabled = true
        }
        manager.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "Burin agent finished",
            body: "plain-body",
            userInfo: ["workflow_notification_id": "abc"]
        )
        // Delivery is deferred to a MainActor Task; drain it.
        for _ in 0..<20 where deliverer.deliveries.isEmpty {
            await Task.yield()
        }
        XCTAssertEqual(deliverer.deliveries.count, 1)
        XCTAssertEqual(deliverer.deliveries.first?.body, "plain-body")
    }

    // MARK: - Enriched summary context + urgency mapping

    private func drainDeliveries() async {
        for _ in 0..<50 where deliverer.deliveries.isEmpty {
            await Task.yield()
        }
    }

    private func makeManager(summarizer: RecordingSummarizer) -> NotificationManager {
        NotificationManager(
            defaults: defaults,
            localNotificationDeliverer: deliverer,
            settingsPath: configPath,
            summarize: summarizer.summarize
        )
    }

    func testNeedsInputThreadsPendingQuestionIntoSummaryContext() async {
        writeSettings {
            $0.enabled = true
            $0.summary.enabled = true
        }
        let recorder = RecordingSummarizer(
            stubbed: NotificationSummaryOutcome(headline: "Answer the scope question", urgency: "attention")
        )
        let mgr = makeManager(summarizer: recorder)

        mgr.notifyNeedsInput(
            title: "Waiting for your input",
            body: "my-project",
            detail: "Should I refactor the parser or leave it?",
            userInfo: ["project_root": "/tmp/proj"]
        )
        await drainDeliveries()

        XCTAssertEqual(recorder.calls.count, 1)
        XCTAssertEqual(recorder.calls.first?.event, .needsInput)
        // The actual question — not the toast label — is what reaches the summary.
        XCTAssertEqual(recorder.calls.first?.detail, "Should I refactor the parser or leave it?")
        XCTAssertEqual(deliverer.deliveries.first?.body, "Answer the scope question")
    }

    func testTheFinishedTurnsModelWritesItsSummaryAfterThePickerMoves() async {
        writeSettings {
            $0.enabled = true
            $0.onlyWhenUnfocused = false
            $0.summary.enabled = true
        }
        let registry = ModelRegistry.shared
        await NotebookProbe.preserveModelSelection(in: self)
        XCTAssertTrue(registry.selectProvider(.openai))
        await registry.waitForSelection()
        XCTAssertEqual(registry.selectedModel.provider, .openai)
        let recorder = RecordingSummarizer(stubbed: nil)
        let mgr = makeManager(summarizer: recorder)

        BackgroundCompletionNotifier.shared.deliver(
            for: HarnSessionEntry(
                kind: .agentLoop, label: "chat", projectRoot: "/tmp/proj", task: "Explain the parser",
                model: "chat-model", provider: "mlx", state: .finished
            ),
            through: mgr
        )
        await drainDeliveries()

        XCTAssertEqual(
            recorder.calls.map(\.sessionRoute), [SessionTitleService.SessionRoute(provider: "mlx", model: "chat-model")]
        )
    }

    func testNeedsInputIsAttentionEvenWithoutSummary() {
        writeSettings { $0.enabled = true }
        manager.notifyNeedsInput(
            title: "Waiting for your input",
            body: "my-project",
            detail: "a question",
            userInfo: [:]
        )
        XCTAssertEqual(deliverer.deliveries.count, 1)
        XCTAssertEqual(deliverer.deliveries.first?.urgency, .attention)
    }

    func testTurnCompleteThreadsLastMessageAndStaysNormal() async {
        writeSettings {
            $0.enabled = true
            $0.summary.enabled = true
        }
        let recorder = RecordingSummarizer(
            stubbed: NotificationSummaryOutcome(headline: "Refactored the parser", urgency: "normal")
        )
        let mgr = makeManager(summarizer: recorder)

        mgr.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "Burin agent finished",
            body: "my-project",
            detail: "I finished refactoring the parser and all tests pass.",
            userInfo: ["project_root": "/tmp/proj"]
        )
        await drainDeliveries()

        XCTAssertEqual(recorder.calls.first?.event, .turnComplete)
        XCTAssertEqual(
            recorder.calls.first?.detail,
            "I finished refactoring the parser and all tests pass."
        )
        XCTAssertEqual(deliverer.deliveries.first?.body, "Refactored the parser")
        XCTAssertEqual(deliverer.deliveries.first?.urgency, .normal)
    }

    func testSummaryUrgencyEscalatesTurnCompleteToAttention() async {
        writeSettings {
            $0.enabled = true
            $0.summary.enabled = true
        }
        let recorder = RecordingSummarizer(
            stubbed: NotificationSummaryOutcome(headline: "Build is broken", urgency: "attention")
        )
        let mgr = makeManager(summarizer: recorder)

        mgr.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "Burin agent finished",
            body: "my-project",
            detail: "Left the build red.",
            userInfo: ["project_root": "/tmp/proj"]
        )
        await drainDeliveries()

        XCTAssertEqual(deliverer.deliveries.first?.urgency, .attention)
    }

    func testTurnCompletePlainPathIsNormalUrgency() {
        writeSettings { $0.enabled = true }
        manager.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "Burin agent finished",
            body: "my-project",
            userInfo: ["workflow_notification_id": "abc"]
        )
        XCTAssertEqual(deliverer.deliveries.count, 1)
        XCTAssertEqual(deliverer.deliveries.first?.urgency, .normal)
    }

    func testUrgencyEscalationNeverLowersBaseline() {
        // A normal summary must not quiet the needs-input baseline.
        XCTAssertEqual(NotificationUrgency.attention.escalated(by: .normal), .attention)
        XCTAssertEqual(NotificationUrgency.normal.escalated(by: .attention), .attention)
        XCTAssertEqual(NotificationUrgency.normal.escalated(by: .normal), .normal)
        XCTAssertEqual(NotificationUrgency.from("attention"), .attention)
        XCTAssertEqual(NotificationUrgency.from("normal"), .normal)
        XCTAssertEqual(NotificationUrgency.from(nil), .normal)
    }

    func testTurnOutcomeSoundChannelIsIndependentOfTheBanner() {
        writeSettings {
            $0.enabled = true
            $0.channels.sound = false
        }
        manager.notifyAgentOutcome(
            outcome: .completed,
            isActive: false,
            title: "Burin agent finished",
            body: "demo",
            userInfo: [:]
        )
        XCTAssertEqual(deliverer.deliveries.count, 1)
        XCTAssertEqual(deliverer.deliveries.first?.playsSound, false)
    }

    func testSystemNotificationsAreUnavailableForBareExecutableLaunches() {
        XCTAssertFalse(SystemNotificationSupport.canUseUserNotifications(
            bundleURL: URL(fileURLWithPath: "/tmp/burin"),
            bundleIdentifier: "com.burin.code",
            packageType: "APPL",
            isXCTestProcess: false
        ))
    }

    func testSystemNotificationsRequireApplicationBundleMetadata() {
        let appURL = URL(fileURLWithPath: "/Applications/Burin Code.app")

        XCTAssertTrue(SystemNotificationSupport.canUseUserNotifications(
            bundleURL: appURL,
            bundleIdentifier: "com.burin.code",
            packageType: "APPL",
            isXCTestProcess: false
        ))
        XCTAssertFalse(SystemNotificationSupport.canUseUserNotifications(
            bundleURL: appURL,
            bundleIdentifier: "",
            packageType: "APPL",
            isXCTestProcess: false
        ))
        XCTAssertFalse(SystemNotificationSupport.canUseUserNotifications(
            bundleURL: appURL,
            bundleIdentifier: "com.burin.code",
            packageType: nil,
            isXCTestProcess: false
        ))
    }

    func testSystemNotificationsAreUnavailableUnderXCTest() {
        XCTAssertFalse(SystemNotificationSupport.canUseUserNotifications(
            bundleURL: URL(fileURLWithPath: "/Applications/Burin Code.app"),
            bundleIdentifier: "com.burin.code",
            packageType: "APPL",
            isXCTestProcess: true
        ))
    }
}
