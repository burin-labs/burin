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
    let gitHubService: GitHubService
    let sessionReadiness: BurinSessionReadiness
    let terminalTabManager = TerminalTabManager()
    let ambientAdvisor = AmbientAdvisorController()
    let harnSidebarStore = HarnOrchestratorSidebarStore()
    let workflowProposalStore = WorkflowProposalSidebarStore()
    let crystallizationInboxStore = CrystallizationInboxStore()
    let sliceService = FlowSliceService()
    let dashboardHomeViewModel = DashboardViewModel()
    /// Outlives the debugger's sidebar, so hiding it loses no recording in progress.
    let recordedRuns = TestbenchReplayStore()
    let harnNotebook = HarnNotebook()
    let harnNotebookRunner = HarnNotebookRunner()
    /// Starts auto-save with the window.
    let autoSaveService = AutoSaveService.shared

    /// The window these belong to, from when it first shows until it closes.
    weak var window: NSWindow? {
        didSet {
            guard window !== oldValue else { return }
            if let oldValue { ProjectWindows.shared.remove(oldValue) }
            guard let window else { return }
            // macOS can keep a closed window, and its views, for a while.
            guard !isWindowClosed else { return self.window = nil }
            ProjectWindows.shared.add(window, self)
            SystemIntegrationActionHandler.shared.handOut()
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

    /// The commands this window can carry out now, with how many views take each.
    private(set) var commandViews: [Notification.Name: Int] = [:]

    func countView(taking name: Notification.Name, by change: Int) {
        let count = commandViews[name, default: 0] + change
        commandViews[name] = count > 0 ? count : nil
        ProjectWindows.shared.updateCommands()
        if name == .focusAIChatInput { updateMessageBox() }
    }

    /// What the message box gets with the keyboard. It may not be on screen yet.
    private struct MessageBoxRequest {
        let texts: [String]
        let start: String
        let asked: Date
    }
    private var waitingForMessageBox: MessageBoxRequest?
    var messageBoxTime: () -> Date = Date.init

    static let buildRequest = "Run the build command for this project and report any errors."

    /// Opens the chat and adds to what is in its message box. Only the person sends it.
    func fillMessageBox(_ text: String) {
        waitingForMessageBox = MessageBoxRequest(
            texts: (waitingForMessageBox?.texts ?? []) + [text], start: "", asked: messageBoxTime()
        )
        NotificationCenter.default.post(name: .focusAIChat, object: self)
        updateMessageBox()
    }

    /// Gives the message box the keyboard. `start` goes only into an empty one.
    func focusMessageBox(start: String = "") {
        waitingForMessageBox = MessageBoxRequest(
            texts: waitingForMessageBox?.texts ?? [], start: start, asked: messageBoxTime()
        )
        updateMessageBox()
    }

    private func updateMessageBox() {
        DispatchQueue.main.async { [self] in
            guard commandViews[.focusAIChatInput] != nil, let request = waitingForMessageBox else { return }
            waitingForMessageBox = nil
            // A box that comes much later must not take the keyboard. Texts stay.
            guard !request.texts.isEmpty || messageBoxTime().timeIntervalSince(request.asked) < 5 else { return }
            let text = request.texts.isEmpty ? request.start : request.texts.joined(separator: "\n")
            putCaretAtEndOfMessageBox()
            NotificationCenter.default.post(
                name: .focusAIChatInput, object: text.isEmpty ? self : conversation,
                userInfo: [
                    AssistiveCommandUserInfoKey.insertText: text,
                    AssistiveCommandUserInfoKey.onlyIfEmpty: request.texts.isEmpty
                ]
            )
        }
    }

    private var messageBoxCaret: AnyCancellable?

    /// A text field selects its text when it gets the keyboard, and the first
    /// key would replace it all. Nothing to do if the box has the keyboard already.
    /// The selecting is over one turn after the change, or when a key or click comes.
    func putCaretAtEndOfMessageBox() {
        var field: NSTextView?
        let finish = { [weak self] in
            field?.moveToEndOfDocument(nil)
            self?.messageBoxCaret = nil
        }
        let caret = window?.publisher(for: \.firstResponder, options: .new)
            .compactMap { ($0 as? NSTextView).flatMap { $0.isFieldEditor ? $0 : nil } }
            .first()
            .handleEvents(receiveOutput: { field = $0 })
            .receive(on: DispatchQueue.main)
            .sink { _ in finish() }
        let input = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { event in
            finish()
            return event
        }
        messageBoxCaret = AnyCancellable {
            caret?.cancel()
            if let input { NSEvent.removeMonitor(input) }
        }
    }

    /// The window's folder. Set with the window.
    weak var fileSystem: FileSystemModel?

    /// The project that is open here, or that a waiting request will open. A
    /// window without one shows the start page.
    var projectPath: String? {
        let path = requests.lazy.compactMap(\.projectPath).first ?? fileSystem?.rootPath
        return path.map { ($0 as NSString).standardizingPath }
    }

    /// Opens what was asked for outside Burin, from when the window has started
    /// until it closes.
    private var opener: ((SystemIntegrationAction) -> Void)?
    /// What was asked for before that, or behind a request still waiting for
    /// its project.
    var requests: [SystemIntegrationAction] = []

    func take(_ request: SystemIntegrationAction) {
        if let opener { opener(request) } else { requests.append(request) }
    }

    func startTakingRequests(_ open: @escaping (SystemIntegrationAction) -> Void) {
        guard !isWindowClosed else { return }
        opener = open
        takeRequestsAgain()
    }

    func takeRequestsAgain() {
        let waiting = requests
        requests = []
        waiting.forEach(take)
    }

    /// Requests for another project than the one this window has now.
    func handOverRequests(notFor project: String?, because reason: String) {
        var left: [SystemIntegrationAction] = []
        if let pending = conversation.pendingSystemIntegrationAction, !pending.belongs(to: project) {
            conversation.pendingSystemIntegrationAction = nil
            conversation.deferredProjectPromptID = nil
            // Stop ends a request too.
            if pending.isCurrent(generation: conversation.executionGeneration) { left.append(pending.action) }
        }
        // A window that is still starting keeps all of them.
        if opener != nil || isWindowClosed {
            left += requests.filter { isWindowClosed || $0.projectPath != project }
            requests.removeAll { isWindowClosed || $0.projectPath != project }
        }
        for action in left { SystemIntegrationActionHandler.shared.handOver(action, because: reason) }
    }

    let documents = OpenDocuments()
    let selection = SelectedFile()
    let caret = EditorCaret()
    let codeDestination = CodeDestination()
    private(set) lazy var inlineEdits = InlineEditService(documents: documents, split: selection.splitState) { [weak self] in
        try await InlineEditService.askModel($0, filePath: $1, openProject: self?.projectPath)
    }
    let paneSizes = WorkbenchPaneSizes(LayoutPreference.load())
    let windowButtonSpace = WindowButtonSpace()

    private var heldRunConfigurations: RunConfigurationManager?
    /// A test can hold the search, and with it the opening of a project.
    var detectRunConfigurations: RunConfigurationManager.ConfigurationDetector = { RunConfigurationDetector().detect(in: $0) }

    /// The run configurations of a project, which all windows on it share. Two
    /// lists would save over each other. A window opens its project only after
    /// it appears, so it is among the open ones by then. Asking for another
    /// project's list lets go of this window's hold on the last, no other's.
    func runConfigurations(in projectRoot: String) -> RunConfigurationManager {
        let path = (projectRoot as NSString).standardizingPath
        let held = [heldRunConfigurations] + ProjectWindows.shared.open.map(\.heldRunConfigurations)
        let manager = held.lazy.compactMap { $0 }.first { $0.projectPath == path }
            ?? RunConfigurationManager(projectRoot: path, detectConfigurations: detectRunConfigurations)
        heldRunConfigurations = manager
        return manager
    }

    private var isWindowClosed = false
    /// The user was asked about this window's unsaved files.
    var didAnswerForEdits = false

    /// Asks about the unsaved files only this window has, and about a reply
    /// still being written.
    func mayLeaveProject(keepsReply: Bool = false) -> Bool {
        LeaveProjectQuestion.mayLeave(
            unsaved: documents.unsavedOnlyHere, stopsReply: conversation.isProcessing && !keepsReply
        )
    }

    /// The user closed the window; false keeps it open.
    func mayCloseWindow() -> Bool {
        didAnswerForEdits = mayLeaveProject()
        return didAnswerForEdits
    }

    func windowWillClose() {
        isWindowClosed = true
        window = nil
        opener = nil
        handOverRequests(notFor: nil, because: "Its window closed first.")
        // Nobody can follow or stop a reply whose window is gone.
        if conversation.isProcessing { conversation.cancelCurrentOperation() }
        terminalTabManager.endAll()
        // Quitting must not ask again about edits just given up, but has to
        // about those nobody was asked about.
        if didAnswerForEdits {
            documents.closeAll()
            // Nor may a crash offer them again.
            UnsavedChangesManager.shared.updateCrashCopies()
        }
        documents.isInWindow = false
    }

    init(gitHubService: GitHubService = GitHubService(), sessionReadiness: BurinSessionReadiness = .shared) {
        (self.gitHubService, self.sessionReadiness) = (gitHubService, sessionReadiness)
        conversation.windowServices = self
        selection.outline.didJump = { [weak self] in self?.go(to: $0) }
    }

    /// Goes to a line of a file, now or as soon as its editor is on screen.
    func go(to jump: SelectedFile.Jump, takesKeyboard: Bool = true, isFromClosingField: Bool = false) {
        guard documents.all[jump.path] != nil || FileManager.default.fileExists(atPath: jump.path)
                || OpenDocuments.document(at: jump.path) != nil else {
            NotificationManager.shared.addNotification(.error("Could not open \(URL(fileURLWithPath: jump.path).lastPathComponent)"))
            return
        }
        selection.go(to: jump, takesKeyboard: takesKeyboard, isFromClosingField: isFromClosingField)
    }
}

extension EditorView {
    var conversation: ConversationManager { services.conversation }
    var gitService: GitService { services.gitService }
    var gitHubService: GitHubService { services.gitHubService }
    var terminalTabManager: TerminalTabManager { services.terminalTabManager }
    var ambientAdvisor: AmbientAdvisorController { services.ambientAdvisor }
    var splitState: EditorSplitState { services.selection.splitState }
    var harnSidebarStore: HarnOrchestratorSidebarStore { services.harnSidebarStore }
    var workflowProposalStore: WorkflowProposalSidebarStore { services.workflowProposalStore }
    var crystallizationInboxStore: CrystallizationInboxStore { services.crystallizationInboxStore }
    var sliceService: FlowSliceService { services.sliceService }
    var dashboardHomeViewModel: DashboardViewModel { services.dashboardHomeViewModel }
    var harnNotebook: HarnNotebook { services.harnNotebook }
    var harnNotebookRunner: HarnNotebookRunner { services.harnNotebookRunner }
    var caret: EditorCaret { services.caret }
    var runConfigurations: RunConfigurationManager? { fileSystem.rootPath.map { services.runConfigurations(in: $0) } }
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
