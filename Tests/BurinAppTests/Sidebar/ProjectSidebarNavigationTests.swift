#if DEBUG // uses applyTestState, which release builds leave out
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
        let request = HitlRequestSummary(
            id: "ask", requestID: "ask", traceID: "t", kind: .question, agentLabel: "Agent",
            title: "Rename this branch?", context: nil, requestedAt: nil, reviewers: [], approversOnRecord: [],
            approvalQuorum: nil, dualControlThreshold: nil, dualControlTotalApprovers: nil, escalationRole: nil,
            rawPayload: "{}")
        store.hitlRequests = [request]

        var texts = try inboxTexts(store)
        XCTAssertTrue(texts.contains("Rename this branch?"), "An empty notification list must not hide a request.")

        store.workflowNotifications = [.hitl(request)] + (1...130).map(notification)
        texts = try inboxTexts(store)
        let requestAt = try XCTUnwrap(texts.firstIndex(of: "Rename this branch?"))
        let notificationAt = try XCTUnwrap(texts.firstIndex(of: "Finished 1"))
        XCTAssertLessThan(requestAt, notificationAt)
        XCTAssertFalse(texts.contains(WorkflowNotificationPayload.hitl(request).title), "The request is listed twice.")
        XCTAssertEqual(store.inboxCount, 131)
        XCTAssertEqual(store.inboxAccessibilityLabel, "Inbox, requests: 1, notifications: 130")
    }

    /// Through the real window: a link opens a hidden sidebar, and hiding it keeps the page.
    func testLinksOpenAHiddenSidebarAndThePageSurvivesHidingIt() throws {
        AccessibilityProbe.enable()
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("SidebarNavigation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let files = FileSystemModel()
        files.rootPath = project.path
        let services = EditorServices()
        services.paneSizes.fileTree = 260
        // Widths are saved for every test process; a wide panel leaves room for one tab only.
        services.paneSizes.assistant = 320
        let hosting = NSHostingView(rootView: EditorView(
            initialProjectPath: nil, launchOptions: FirstRunLaunchOptions(arguments: []),
            services: services, fileSystem: files))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.contentView = nil }
        settle(1)
        func shows(_ label: String) -> Bool { !AccessibilityProbe.elements(label, in: hosting).isEmpty }
        func post(_ name: Notification.Name) {
            NotificationCenter.default.post(name: name, object: nil)
            settle(0.6)
        }
        func hideSidebar() {
            XCTAssertTrue(shows("Files"))
            post(.toggleFileSidebar)
            XCTAssertFalse(shows("Files"))
        }

        // The last hidden state is saved, so start from a sidebar that is showing.
        if !shows("Files") { post(.toggleFileSidebar) }
        hideSidebar()
        post(.openWorkflowNotification)
        XCTAssertTrue(shows("Refresh Inbox"), "A system notification must open the Inbox.")

        hideSidebar()
        post(.openTrustRecords)
        XCTAssertTrue(shows("Refresh Trust"))

        hideSidebar()
        post(.toggleFileSidebar)
        XCTAssertTrue(shows("Refresh Trust"), "Hiding the sidebar lost the page.")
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

    private func notification(_ number: Int) -> WorkflowNotificationPayload {
        WorkflowNotificationPayload(
            id: "run:\(number)", kind: .completed, title: "Finished \(number)", detail: nil, workflowID: nil,
            triggerID: nil, eventID: nil, transcriptID: nil, resourceURL: nil, requiredAction: nil, occurredAt: nil,
            allowsReplay: false, allowsDrop: false)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }
}
#endif
