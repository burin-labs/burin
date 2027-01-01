import BurinCore
import Combine
import SwiftUI

/// The services the main window owns.
///
/// The window holds them without observing them, because most publish far more
/// often than the window's structure changes: a streamed reply publishes per
/// token. A view that draws one of their values observes it itself, through
/// its own `@ObservedObject`, `Observing`, or `onChange(in:of:perform:)`.
@MainActor
final class EditorServices: ObservableObject {
    let conversation = ConversationManager()
    let gitService = GitService()
    let terminalTabManager = TerminalTabManager()
    let ambientAdvisor = AmbientAdvisorController()
    let splitState = EditorSplitState()
    let harnSidebarStore = HarnOrchestratorSidebarStore()
    let workflowProposalStore = WorkflowProposalSidebarStore()
    let crystallizationInboxStore = CrystallizationInboxStore()
    let sliceService = FlowSliceService()
    let dashboardHomeViewModel = DashboardViewModel()
    let harnNotebook = HarnNotebook()
    let harnNotebookRunner = HarnNotebookRunner()
    /// Starts auto-save with the window.
    let autoSaveService = AutoSaveService.shared

    let caret = EditorCaret()
    let paneSizes = WorkbenchPaneSizes(LayoutPreference.load())
    let windowButtonSpace = WindowButtonSpace()

    /// The window these belong to, from when it first shows until it closes.
    weak var window: NSWindow? {
        didSet { if let window, !isWindowClosed { ProjectWindows.shared.add(window, self) } }
    }
    let id = UUID()

    /// Whether a menu command or shortcut is meant for this window.
    var isInFront: Bool { !isWindowClosed && (ProjectWindows.shared.front.map { $0 === window } ?? true) }

    /// The user was asked about this window's unsaved files.
    private var didAnswerForEdits = false

    /// Asks about unsaved files and a reply still being written.
    func mayLeaveProject() -> Bool {
        let others = ProjectWindows.shared.open.filter { $0 !== self }.map(\.id)
        return LeaveProjectQuestion.mayLeave(
            unsaved: UnsavedChangesManager.shared.unsavedDocuments(in: id, notHeldBy: others),
            stopsReply: conversation.isProcessing
        )
    }

    /// The user closed the window; false keeps it open.
    func mayCloseWindow() -> Bool {
        didAnswerForEdits = mayLeaveProject()
        return didAnswerForEdits
    }

    /// Opening a project finishes later, and must not sign a closed window up again.
    private(set) var isWindowClosed = false

    /// Drops the closures that hold the window's view, and so these services.
    func windowWillClose() {
        isWindowClosed = true
        if let window { ProjectWindows.shared.remove(window) }
        // Quitting must not ask again about edits just given up.
        if didAnswerForEdits { UnsavedChangesManager.shared.setOpenDocuments([:], in: id) }
        UnsavedChangesManager.shared.windowDidClose(id)
        SystemIntegrationActionHandler.shared.unregister(conversation)
        LocalAgentConversationAttachCoordinator.shared.unregister(conversation)
        conversation.pendingChatDebugLaunch = nil
    }
}

extension EditorView {
    var conversation: ConversationManager { services.conversation }
    var gitService: GitService { services.gitService }
    var terminalTabManager: TerminalTabManager { services.terminalTabManager }
    var ambientAdvisor: AmbientAdvisorController { services.ambientAdvisor }
    var splitState: EditorSplitState { services.splitState }
    var harnSidebarStore: HarnOrchestratorSidebarStore { services.harnSidebarStore }
    var workflowProposalStore: WorkflowProposalSidebarStore { services.workflowProposalStore }
    var crystallizationInboxStore: CrystallizationInboxStore { services.crystallizationInboxStore }
    var sliceService: FlowSliceService { services.sliceService }
    var dashboardHomeViewModel: DashboardViewModel { services.dashboardHomeViewModel }
    var harnNotebook: HarnNotebook { services.harnNotebook }
    var harnNotebookRunner: HarnNotebookRunner { services.harnNotebookRunner }
    var caret: EditorCaret { services.caret }
    var paneSizes: WorkbenchPaneSizes { services.paneSizes }

    var secrets: SecretsManager { .shared }
    var modelRegistry: ModelRegistry { .shared }
    var lspManager: LSPManager { .shared }
    var diagnosticsManager: DiagnosticsManager { .shared }
    var pendingEditsManager: PendingEditsManager { .shared }
    var notificationManager: NotificationManager { .shared }
    var recentProjects: RecentProjectsManager { .shared }
    var projectState: ProjectStateManager { .shared }
    var performanceMonitor: PerformanceMonitorService { .shared }
    var worktreeSyncStatusStore: WorktreeSyncStatusStore { .shared }
}
