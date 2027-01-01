#if DEBUG // uses applyTestState, which release builds leave out
import AcceptanceSupport
import AppKit
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class ProjectSidebarNavigationTests: XCTestCase {
    func testEveryOldTabNameStillLeadsSomewhereSensible() {
        let old: [String: ProjectSidebarTab] = [
            "Files": .files, "Tasks": .tasks, "Inbox": .inbox, "Slices": .slices, "Trust": .trust,
            "Triggers": .triggers, "Runs": .runs, "Replay": .replay, "Failed work": .dlq,
            "Requests": .inbox, "Workflow Center": .workflows, "Workflows": .workflows
        ]
        for (name, page) in old {
            XCTAssertEqual(ProjectSidebarTab(savedName: name), page, name)
        }
        XCTAssertEqual(ProjectSidebarTab(savedName: "A tab that never existed"), .files)
    }

    func testEveryPageIsATabOrOpensFromWorkflowsAndComesBack() throws {
        XCTAssertEqual(ProjectSidebarTab.tabs.count, 5)
        XCTAssertEqual(
            Set(ProjectSidebarTab.tabs + ProjectSidebarTab.workflowPages), Set(ProjectSidebarTab.allCases))

        // The links must work while the local orchestrator does not.
        let store = HarnOrchestratorSidebarStore()
        store.applyTestState(runtimeState: .unavailable(message: "Not installed"))
        for page in ProjectSidebarTab.workflowPages {
            var shown = ProjectSidebarTab.workflows
            let selection = Binding(get: { shown }, set: { shown = $0 })
            try sidebar(store, selection).inspect()
                .find(viewWithAccessibilityIdentifier: "sidebar.workflows.\(page.rawValue)").button().tap()
            XCTAssertEqual(shown, page)
            try sidebar(store, selection).inspect()
                .find(viewWithAccessibilityIdentifier: "sidebar.backToWorkflows").button().tap()
            XCTAssertEqual(shown, .workflows, "\(page.rawValue) has no way back.")
        }
    }

    func testRequestsStayAboveNotificationsAndAreCountedOnce() throws {
        let store = HarnOrchestratorSidebarStore()
        store.applyTestState(runtimeState: .unavailable(message: "Not installed"))
        let request = request(1)
        store.hitlRequests = [request]

        var texts = try inboxTexts(store)
        XCTAssertTrue(texts.contains("Rename branch 1?"), "An empty notification list must not hide a request.")

        store.workflowNotifications = [.hitl(request)] + (1...130).map(notification)
        texts = try inboxTexts(store)
        let requestAt = try XCTUnwrap(texts.firstIndex(of: "Rename branch 1?"))
        let notificationAt = try XCTUnwrap(texts.firstIndex(of: "Finished 1"))
        XCTAssertLessThan(requestAt, notificationAt)
        XCTAssertFalse(texts.contains(WorkflowNotificationPayload.hitl(request).title), "The request is listed twice.")
        XCTAssertEqual(store.inboxCount, 131)
        XCTAssertEqual(store.inboxAccessibilityLabel, "Inbox, requests: 1, notifications: 130")
    }

    func testRequestsTakeTheHeightTheyNeedUpToHalfThePage() throws {
        let store = HarnOrchestratorSidebarStore()
        func heightOfRequests(_ count: Int) throws -> CGFloat {
            store.hitlRequests = (1...count).map(request)
            let hosting = NSHostingView(rootView: HarnSidebarSectionView(
                store: store, proposalStore: WorkflowProposalSidebarStore(), section: .inbox))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 800),
                                  styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            defer { window.contentView = nil }
            func scrolls(_ view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
            }
            TestWait.steady("the requests' height") { scrolls(hosting).first?.frame.height }
            let requests = try XCTUnwrap(scrolls(hosting).first)
            if count == 1 {
                XCTAssertEqual(requests.frame.height, try XCTUnwrap(requests.documentView).frame.height, accuracy: 1)
            }
            return requests.frame.height
        }
        let one = try heightOfRequests(1)
        XCTAssertGreaterThan(one, 60)
        XCTAssertLessThan(one, 300)
        let many = try heightOfRequests(12)
        XCTAssertGreaterThan(many, one)
        XCTAssertLessThanOrEqual(many, 400)
    }

    func testAQuietWorkflowsPageShowsOnlyItsLinks() throws {
        let store = HarnOrchestratorSidebarStore()
        store.applyTestState(runtimeState: .running(bind: "127.0.0.1:7777"))
        func texts() throws -> [String] {
            try HarnSidebarSectionView(
                store: store, proposalStore: WorkflowProposalSidebarStore(), section: .workflowCenter)
                .inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        }
        let tooltips = Set(ProjectSidebarTab.allCases.map(\.help))
        XCTAssertEqual(
            try texts().filter { !tooltips.contains($0) },
            ["Workflows"] + ProjectSidebarTab.workflowPages.map(\.title))

        store.hitlRequests = [request(1)]
        XCTAssertTrue(try texts().contains("Waiting for your answer"))
        store.applyTestState(runtimeState: .notRunning(bind: nil))
        XCTAssertTrue(try texts().contains("Orchestrator not running."))
    }

    /// Through the real window: a link opens a hidden sidebar, and hiding it keeps the page.
    func testLinksOpenAHiddenSidebarAndThePageSurvivesHidingIt() throws {
        AccessibilityProbe.enable(for: self)
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("SidebarNavigation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let files = FileSystemModel()
        files.rootPath = project.path
        let services = EditorServices()
        services.paneSizes.fileTree = 260
        // A wide panel leaves room for one tab only.
        services.paneSizes.assistant = 320
        let hosting = NSHostingView(rootView: EditorView(
            initialProjectPath: nil, launchOptions: FirstRunLaunchOptions(arguments: []),
            services: services, fileSystem: files))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.contentView = nil }
        func shows(_ label: String) -> Bool { !AccessibilityProbe.elements(label, in: hosting).isEmpty }
        func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: nil) }
        func hideSidebar() {
            TestWait.until("the sidebar") { shows("Files") }
            post(.toggleFileSidebar)
            TestWait.until("the sidebar hidden") { !shows("Files") }
        }

        // A window takes commands only once it has appeared, some turns after its first layout.
        TestWait.until("the sidebar") { shows("Files") }
        TestWait.steady("the window's opening", turns: 30) { shows("Files") }
        hideSidebar()
        post(.openWorkflowNotification)
        TestWait.until("the Inbox after a system notification") { shows("Refresh Inbox") }

        hideSidebar()
        post(.openTrustRecords)
        TestWait.until("the trust records") { shows("Refresh Trust") }

        hideSidebar()
        post(.toggleFileSidebar)
        TestWait.until("the page that was open when the sidebar was hidden") { shows("Refresh Trust") }

        XCTAssertEqual(services.paneSizes.fileTree, 260, "Changing pages must keep the width the person chose.")
    }

    private func sidebar(
        _ store: HarnOrchestratorSidebarStore, _ selection: Binding<ProjectSidebarTab>
    ) -> ProjectSidebarView {
        ProjectSidebarView(
            fileSystem: FileSystemModel(), selection: SelectedFile(), highlightedDirectoryPath: .constant(nil),
            orchestratorStore: store, proposalStore: WorkflowProposalSidebarStore(), taskStore: BackgroundTaskStore(),
            crystallizationStore: CrystallizationInboxStore(), sliceService: FlowSliceService(), selectedTab: selection)
    }

    private func inboxTexts(_ store: HarnOrchestratorSidebarStore) throws -> [String] {
        try HarnSidebarSectionView(store: store, proposalStore: WorkflowProposalSidebarStore(), section: .inbox)
            .inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
    }

    private func request(_ number: Int) -> HitlRequestSummary {
        HitlRequestSummary(
            id: "ask-\(number)", requestID: "ask-\(number)", traceID: "t", kind: .question, agentLabel: "Agent",
            title: "Rename branch \(number)?", context: nil, requestedAt: nil, reviewers: [], approversOnRecord: [],
            approvalQuorum: nil, dualControlThreshold: nil, dualControlTotalApprovers: nil, escalationRole: nil,
            rawPayload: "{}")
    }

    private func notification(_ number: Int) -> WorkflowNotificationPayload {
        WorkflowNotificationPayload(
            id: "run:\(number)", kind: .completed, title: "Finished \(number)", detail: nil, workflowID: nil,
            triggerID: nil, eventID: nil, transcriptID: nil, resourceURL: nil, requiredAction: nil, occurredAt: nil,
            allowsReplay: false, allowsDrop: false)
    }
}
#endif
