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

    /// The window showing these services, once it has one.
    weak var window: NSWindow? {
        didSet {
            guard window !== oldValue else { return }
            if let oldValue { ProjectWindows.shared.remove(oldValue) }
            if let window { ProjectWindows.shared.add(window) }
        }
    }

    private var isInFront: Bool { window != nil && window === ProjectWindows.shared.front }

    /// Whether a command is meant for this window. Its object can name the
    /// window, by these services or by a conversation in it, wherever that
    /// window is. Without one the command came from a click or a key, and is
    /// for the window in front.
    func takes(_ command: Notification) -> Bool {
        switch command.object {
        case let destination as EditorServices: destination === self
        case let sender as ConversationManager: sender.windowServices === self
        default: isInFront
        }
    }

    let documents = OpenDocuments()
    let selection = SelectedFile()
    let caret = EditorCaret()
    let paneSizes = WorkbenchPaneSizes(LayoutPreference.load())
    let windowButtonSpace = WindowButtonSpace()

    init() { conversation.windowServices = self }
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
    var openDocuments: OpenDocuments { services.documents }
    var selectedFilePath: String? {
        get { services.selection.path }
        nonmutating set { services.selection.path = newValue }
    }
    /// For lists the person chooses a file from.
    func chosenFile(isFromClosingField: Bool = false) -> Binding<String?> {
        let selection = services.selection
        return Binding { selection.path } set: { selection.open($0, isFromClosingField: isFromClosingField) }
    }
    func openToType(_ path: String?) { services.selection.open(path) }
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
