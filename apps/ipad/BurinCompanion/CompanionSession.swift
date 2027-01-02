import BurinCompanionKit
import Foundation
import Network
import Observation
import UIKit

/// The iPad's view of one paired IDE: discovery, pairing, the live
/// transcript, and the agent's open question. It holds no agent policy; every
/// decision is made on the IDE side.
@MainActor
@Observable
final class CompanionSession {
    enum Link: Equatable {
        case browsing
        case connecting(String)
        /// First pairing: both screens show this code; the person confirms on the Mac.
        case confirmCode(host: String, code: String)
        case connected(host: String, workspace: String?)
        /// A paired Mac dropped; the workbench stays up while we retry.
        case reconnecting(String)
        case failed(String)

        var keepsWorkbench: Bool {
            switch self {
            case .connected, .reconnecting: true
            default: false
            }
        }

        var status: String {
            switch self {
            case .browsing: "Looking for your Mac"
            case .connecting(let host): "Connecting to \(host)"
            case .confirmCode: "Waiting for pairing approval"
            case .connected(let host, _): "Connected to \(host)"
            case .reconnecting(let host): "Reconnecting to \(host)"
            case .failed(let reason): reason
            }
        }
    }

    struct Host: Identifiable, Hashable {
        var id: String { name }
        var name: String
        var endpoint: NWEndpoint
    }

    var link: Link = .browsing
    var hosts: [Host] = []
    var transcript = TranscriptSnapshot(projectID: nil, conversationTitle: nil, isRunning: false, entries: [])
    var question: Question?
    var lastSubmissionID: String?
    /// Projects open on the Mac, and which one this iPad follows.
    var projects = ProjectList(projects: [], selectedID: nil)
    var sessions = CompanionSessionList(sessions: [], selected: nil)
    var gallery: CompanionGallery?
    private var galleryRequestID: UUID?
    private var bindingRequest: CompanionOpenWorkItem?
    func isAwaitingBinding(for notebookID: UUID) -> Bool { bindingRequest?.notebookID == notebookID }
    var historyPage: CompanionHistoryPage?
    var repositoryStatus: CompanionRepositoryStatus?
    private var repositoryRequestID: UUID?
    func refreshRepositoryStatus() {
        guard let target = followedTarget else { return }
        let request = CompanionRepositoryRequest(target: target)
        repositoryRequestID = request.id
        if !isConnected || !send(.requestRepositoryStatus(request)) {
            repositoryStatus = .init(requestID: request.id, target: target, error: "Reconnect your Mac to read repository evidence.")
        }
    }
    private var historyRequestID: UUID?
    private var pendingTarget: CompanionTarget?
    var followedTarget: CompanionTarget? { pendingTarget ?? sessions.selected ?? transcript.target }

    func requestSavedHistory(beforeID: String? = nil) {
        guard let target = followedTarget, case .session = target.conversation else { return }
        let request = CompanionHistoryRequest(target: target, beforeID: beforeID)
        historyRequestID = request.id
        if !isConnected || !send(.requestHistory(request)) {
            historyPage = .init(requestID: request.id, target: target, entries: [], hasMore: false, sourceTruncated: false, error: "Reconnect your Mac, then retry saved history.")
        }
    }
    /// The selected project's atlas, once requested.
    var atlas: AtlasSnapshot?
    /// An atlas request made before the link was up; sent on connect.
    private var pendingAtlasRequest: AtlasRequest?
    /// A project chosen here that the Mac has not confirmed yet: sent now
    /// or on connect, and cleared when the Mac's project list confirms it.
    private var pendingSelection: String?

    /// The project this iPad follows: the person's latest choice, even
    /// before the Mac confirms it. Everything that means "this project"
    /// (binding work, showing an atlas, the picker) reads this.
    var followedProjectID: String? { pendingSelection ?? projects.selectedID }

    /// The followed project's prototypes, newest first, and each one's page
    /// once it has arrived.
    var prototypes: [PrototypeSummary] = []
    var prototypePages: [String: PrototypeArtifact] = [:]
    /// Prototypes asked for and not yet written, so the sidebar can say so.
    var buildingPrototypeIDs: Set<String> = []
    /// A prototype this iPad asked for that just arrived; the workbench opens it.
    var arrivedPrototypeID: String?
    /// Whether a turn ran since the last prototype request was accepted. A
    /// turn that ends without writing the prototype stops the spinner.
    private var buildTurnStarted = false
    /// What the agent most recently accepted (a sketch's id, or an atlas
    /// selection's), for the sidebar's status.
    var lastAcceptedSourceID: String?
    var submitting = false
    /// The latest host notice, shown until the next submit.
    var notice: String?
    /// Submissions held until the agent finishes its current turn.
    var queuedSubmissions: [OutgoingSubmission] = []
    /// What each sent sketch looked like, in send order, so the transcript
    /// shows exactly what the agent saw.
    var sentThumbnails: [String: UIImage] = [:]
    /// The sketch sent but not yet confirmed. A refusal or a dropped
    /// connection puts it back in the queue instead of losing it.
    private var inFlight: OutgoingSubmission?
    private var retainingSubmissions: [String: OutgoingSubmission] = [:]
    private var cancelledSubmissionIDs: Set<String> = []
    private var stopEpochs: [CompanionTarget: UUID] = [:]
    func stopEpoch(for target: CompanionTarget) -> UUID? { stopEpochs[target] }
    private let library: SketchLibrary?

    /// Work on its way to the agent. `sourceID` names what it came from (a
    /// drawing, or the atlas): a newer version from the same source replaces
    /// its queued version, while different sources keep their order.
    struct OutgoingSubmission {
        var submission: Submission
        var thumbnail: UIImage?
        var sourceID: String
        var strokeIDs: Set<String>?
        var ink: Data?
        /// Runs once the Mac accepts it, so nothing reads as sent while it
        /// only waits in this iPad's queue.
        var onAccepted: (@MainActor () -> Void)?
    }

    var isConnected: Bool {
        if case .connected = link { return true }
        return false
    }

    var connectionSummary: String {
        guard isConnected else { return link.status }
        guard followedProjectID != nil else { return String(localized: "Connected · choose a project") }
        guard transcript.isRunning else { return String(localized: "Ready") }
        return transcript.status ?? L10n.Conversation.working
    }

    func isQueued(sourceID: String) -> Bool {
        queuedSubmissions.contains { $0.sourceID == sourceID }
    }

    private var browser: NWBrowser?
    private var connection: CompanionConnection?
    private var handshake: Handshake?
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    /// Whether the Mac has welcomed the current connection.
    private var welcomed = false
    /// A new pairing's welcome, held until the Mac has recorded the pairing
    /// and sends its first live message.
    private var awaitingLive: Welcome?

    /// Where the current connection is in the handshake from `CompanionHandshake`.
    private enum Handshake {
        case awaitingServerHello(HandshakeKey, secret: Data?)
        case open(SecureChannel)
    }
    private let deviceID = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString

    init(library: SketchLibrary? = nil) {
        self.library = library
        cancelledSubmissionIDs = Set(library?.outbox.filter { $0.cancellationRequested == true }.map { $0.submission.id } ?? [])
        queuedSubmissions = library?.outbox.filter { $0.cancellationRequested != true }.map {
            OutgoingSubmission(submission: $0.submission, thumbnail: $0.thumbnail.flatMap(UIImage.init(data:)), sourceID: $0.sourceID, strokeIDs: $0.strokeIDs, ink: $0.ink)
        } ?? []
        pendingTarget = library?.selected.target
        pendingSelection = pendingTarget?.projectID
        #if DEBUG
        if CompanionPreview.isEnabled { return }
        // Screenshots and layout work without a Mac: launch with
        // BURIN_COMPANION_DEMO_ATLAS=<path to an atlas.json>.
        if let path = ProcessInfo.processInfo.environment["BURIN_COMPANION_DEMO_ATLAS"],
           let data = FileManager.default.contents(atPath: path),
           let demo = try? Atlas.decode(data) {
            link = .connected(host: "Demo Mac", workspace: demo.project.name)
            projects = ProjectList(projects: [ProjectSummary(id: "demo", name: demo.project.name, isBusy: false)], selectedID: "demo")
            atlas = AtlasSnapshot(projectID: "demo", state: .ready, atlas: demo)
            transcript = TranscriptSnapshot(projectID: "demo", conversationTitle: "Explain the agent runtime", isRunning: false, entries: [
                CompanionEntry(id: "1", kind: .user, text: "🗺 From the atlas: explain Sources/BurinCore and how it fits with the rest."),
                CompanionEntry(id: "2", kind: .tool, text: "Sources/BurinCore", toolName: "read", label: "Read files", symbol: "doc.text"),
                CompanionEntry(id: "3", kind: .tool, text: "\"CoreToolExecutor\"", toolName: "search", label: "Searched code", symbol: "magnifyingglass"),
                CompanionEntry(id: "4", kind: .assistant, text: "**BurinCore** is the cross-platform agent runtime. The IDE and the TUI both drive it: the Harn VM plans each step, and `CoreToolExecutor` performs file edits and commands on the host.")
            ])
            return
        }
        // BURIN_COMPANION_DEMO_PROTOTYPE=<path to an .html file> opens it as a prototype.
        if let path = ProcessInfo.processInfo.environment["BURIN_COMPANION_DEMO_PROTOTYPE"],
           let html = try? String(contentsOfFile: path, encoding: .utf8) {
            link = .connected(host: "Demo Mac", workspace: "demo")
            projects = ProjectList(projects: [ProjectSummary(id: "demo", name: "demo", isBusy: false)], selectedID: "demo")
            let page = PrototypeArtifact(projectID: "demo", id: "demo", title: PrototypeArtifact.title(fromHTML: html), html: html, updatedAt: Date())
            receivePrototypes(.prototypes(PrototypeList(projectID: "demo", prototypes: [PrototypeSummary(id: page.id, title: page.title, updatedAt: page.updatedAt)])))
            buildingPrototypeIDs = ["demo"]
            receivePrototypes(.prototype(page))
            return
        }
        // BURIN_COMPANION_DEMO_HOSTS=<name,name> lists Macs without browsing.
        if let names = ProcessInfo.processInfo.environment["BURIN_COMPANION_DEMO_HOSTS"] {
            hosts = names.split(separator: ",").map { Host(name: String($0), endpoint: .hostPort(host: "127.0.0.1", port: 9)) }
            return
        }
        #endif
        startBrowsing()
    }

}
extension CompanionSession {
    func startBrowsing() {
        // A search starts over: an attempt still trying to reach a Mac ends.
        let previous = connection
        connection = nil
        handshake = nil
        previous?.close()
        browser?.cancel()
        let browser = NWBrowser(for: .bonjour(type: CompanionWire.bonjourType, domain: nil), using: CompanionConnection.parameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let hosts = results.compactMap { result -> Host? in
                if case let .service(name, _, _, _) = result.endpoint {
                    return Host(name: name, endpoint: result.endpoint)
                }
                return nil
            }
            Task { @MainActor in
                self?.hosts = hosts.sorted { $0.name < $1.name }
                self?.autoConnectIfPaired()
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    /// Resumes with this Mac's stored secret, or asks to pair when there is none.
    func connect(to host: Host) {
        bindingRequest = nil
        link = .connecting(host.name)
        Task {
            let secret = await Self.storedSecret(for: host.name)
            guard case .connecting(host.name) = link else { return }
            open(host, secret: secret)
        }
    }

    func forget(hostName: String) {
        Task.detached { DeviceSecretStore.remove(forHost: hostName) }
    }

    var reconnectHost: String? {
        switch link {
        case .connected(let host, _), .reconnecting(let host): host
        default: nil
        }
    }

    func reconnect() {
        guard let host = reconnectHost else { return }
        let previous = connection
        connection = nil
        handshake = nil
        requeueInFlight()
        previous?.close()
        scheduleReconnect(to: host, immediately: true)
    }

    /// Keychain reads can wait on the system; they never run on the main actor.
    private static func storedSecret(for hostName: String) async -> Data? {
        await Task.detached { DeviceSecretStore.secret(forHost: hostName) }.value
    }

    /// Sends now, or reports that nothing went: callers that hold what the
    /// person typed keep it, so no action is lost while the Mac is away.
    @discardableResult
    func send(_ message: CompanionMessage) -> Bool {
        guard case .open(let channel)? = handshake, let connection, let frame = try? channel.seal(message) else {
            return false
        }
        connection.send(frame: frame)
        return true
    }

    /// Sends a person's direct action (steer, stop, answer), or says why not.
    @discardableResult
    func sendAction(_ message: CompanionMessage) -> Bool {
        guard case .connected = link, send(message) else {
            notice = "Not connected to your Mac. Try again once it reconnects."
            return false
        }
        return true
    }

    @discardableResult
    func control(_ action: CompanionControl.Action) -> Bool {
        guard let target = followedTarget else {
            notice = "Select an open task on your Mac before sending an action."
            return false
        }
        if case .stop = action { stop(target); return true }
        if case .steer(let text) = action { return sendText(text) }
        return sendAction(.control(CompanionControl(target: target, action: action)))
    }

    func hasPendingWork(for target: CompanionTarget?) -> Bool {
        guard let target else { return false }
        return library?.outbox.contains { ($0.acceptedTarget ?? $0.submission.target) == target } == true
            || library?.pendingStops.contains { $0.target == target } == true
            || retainingSubmissions.values.contains { $0.submission.target == target }
    }

    func stop(_ target: CompanionTarget) {
        stopEpochs[target] = UUID()
        let requests = (library?.outbox.filter { ($0.acceptedTarget ?? $0.submission.target) == target }.map(\.submission) ?? [])
            + retainingSubmissions.values.filter { $0.submission.target == target }.map(\.submission)
        let ids = Set(requests.map(\.id))
        cancelledSubmissionIDs.formUnion(ids)
        queuedSubmissions.removeAll { ids.contains($0.submission.id) }
        if let id = inFlight?.submission.id, ids.contains(id) { inFlight = nil; submitting = false }
        let stopControl = transcript.target == target ? transcript.executionID.map { CompanionControl(target: target, action: .stop, executionID: $0) } : nil
        Task {
            do {
                try await library?.requestCancellation(ids)
                if let stopControl { try await library?.retainStop(stopControl) }
                resendWithdrawals()
                if !isConnected, library?.pendingStops.isEmpty == false || library?.withdrawalsReadyForTransport.isEmpty == false {
                    notice = "Stop is saved on this iPad and will be sent when your Mac reconnects."
                }
                for id in ids where retainingSubmissions[id] == nil && library?.outbox.contains(where: { $0.submission.id == id }) != true {
                    cancelledSubmissionIDs.remove(id)
                }
            } catch { notice = "Stop could not be saved: \(error.localizedDescription)" }
        }
    }

    private func resendWithdrawals() {
        guard isConnected else { return }
        for control in library?.stopsReadyForTransport ?? [] { send(.control(control)) }
        for outgoing in library?.withdrawalsReadyForTransport ?? [] {
            send(.withdraw(.init(submission: outgoing.submission)))
        }
    }

    @discardableResult
    func sendText(_ text: String, afterCurrentTurn: Bool = false, replaceGoal: Bool = false, onRetained: ((Bool) -> Void)? = nil) -> Bool {
        guard let target = followedTarget else { return false }
        let mode: WorkIntent.Mode = transcript.isRunning && !afterCurrentTurn ? (replaceGoal ? .retarget : .correct) : .execute
        let attachments: [Attachment] = mode.changesActiveTurn ? [.workIntent(.init(regionID: UUID(), revision: 1, mode: mode))] : []
        submit(OutgoingSubmission(submission: Submission(id: UUID().uuidString, note: text, target: target, attachments: attachments), sourceID: UUID().uuidString), onRetained: onRetained)
        if afterCurrentTurn, transcript.isRunning { notice = "Saved for after this turn." }
        return true
    }

    func selectSession(_ target: CompanionTarget) {
        bindingRequest = nil
        clearProjectScopedState()
        pendingTarget = target
        pendingSelection = target.projectID
        sendAction(.selectSession(target))
    }

    func searchGallery(_ text: String = "") {
        guard let projectID = followedProjectID else { return }
        let query = CompanionGalleryQuery(projectID: projectID, text: text)
        galleryRequestID = query.id
        sendAction(.searchGallery(query))
    }

    var canReuseNotebookForNewTask: Bool {
        guard let library, let target = library.selected.target else { return false }
        return library.canReassign(library.selectedID) && !hasPendingWork(for: target) && !isAwaitingBinding(for: library.selectedID)
    }

    @discardableResult
    func newTask(reusingNotebook: Bool = false) -> CompanionOpenWorkItem? {
        guard isConnected, let library, followedProjectID != nil else {
            notice = "Connect to your Mac and choose a project before starting a task."
            return nil
        }
        if reusingNotebook, !canReuseNotebookForNewTask { return nil }
        let notebook = reusingNotebook || library.selected.target == nil ? library.selected : library.newSketch()
        return openWorkItem(nil, notebookID: notebook.id)
    }

    @discardableResult
    func openWorkItem(_ item: CompanionWorkItem?, notebookID: UUID) -> CompanionOpenWorkItem? {
        guard isConnected, let projectID = item?.projectID ?? followedProjectID else {
            notice = "Connect to your Mac and choose a project before opening a task."
            return nil
        }
        let request = CompanionOpenWorkItem(projectID: projectID, itemID: item?.id, notebookID: notebookID)
        bindingRequest = request
        sendAction(.openWorkItem(request))
        return request
    }

    private func open(_ host: Host, secret: Data?) {
        connection?.close()
        let key = HandshakeKey()
        let connection = CompanionConnection(endpoint: host.endpoint)
        self.connection = connection
        handshake = .awaitingServerHello(key, secret: secret)
        welcomed = false
        awaitingLive = nil
        let hello = HandshakeMessage.clientHello(.init(deviceID: deviceID, mode: secret == nil ? .pair : .resume, publicKey: key.publicKey))
        connection.start { [weak self] event in
            Task { @MainActor in self?.handle(event, host: host, hello: hello, connection: connection) }
        }
    }

    /// Persist before transport. Corrections may steer the selected execution;
    /// a new prompt remains queued until its own task can take another turn.
    func submit(_ outgoing: OutgoingSubmission, onRetained: ((Bool) -> Void)? = nil) {
        notice = nil
        var outgoing = outgoing
        // Bound to the project shown when it was made, so a later switch
        // can't redirect queued work.
        if outgoing.submission.projectID == nil {
            outgoing.submission.projectID = followedProjectID
        }
        if outgoing.submission.target == nil {
            outgoing.submission.target = followedTarget
        }
        guard outgoing.submission.target != nil else {
            notice = "Select a task before sending this drawing. Your ink remains in the notebook."
            onRetained?(false)
            return
        }
        guard let library else {
            notice = "Notebook storage is unavailable. Your request has not been sent."
            onRetained?(false)
            return
        }
        let retained = outgoing
        retainingSubmissions[retained.submission.id] = retained
        Task {
            var saved = false
            defer { onRetained?(saved) }
            do {
                try await library.retain(.init(submission: retained.submission, thumbnail: retained.thumbnail?.pngData(), sourceID: retained.sourceID, strokeIDs: retained.strokeIDs, ink: retained.ink))
                retainingSubmissions.removeValue(forKey: retained.submission.id)
                if cancelledSubmissionIDs.contains(retained.submission.id) {
                    try await library.requestCancellation([retained.submission.id])
                    resendWithdrawals()
                    if !library.outbox.contains(where: { $0.submission.id == retained.submission.id }) {
                        cancelledSubmissionIDs.remove(retained.submission.id)
                    }
                    return
                }
                saved = true
                dispatch(retained)
            } catch {
                retainingSubmissions.removeValue(forKey: retained.submission.id)
                notice = "Could not save this request. Your drawing has not been sent: \(error.localizedDescription)"
            }
        }
    }

    private func dispatch(_ outgoing: OutgoingSubmission) {
        guard !cancelledSubmissionIDs.contains(outgoing.submission.id) else { return }
        if library?.pendingStops.contains(where: { $0.target == outgoing.submission.target }) == true {
            enqueue(outgoing)
            return
        }
        // Without a live link nothing can be sent; queued work flushes when
        // the Mac welcomes this iPad again.
        guard case .open? = handshake, case .connected = link else {
            enqueue(outgoing)
            return
        }
        if submitting || !canDispatch(outgoing.submission) {
            enqueue(outgoing)
            return
        }
        submitting = true
        inFlight = outgoing
        if let thumbnail = outgoing.thumbnail {
            if sentThumbnails.count >= 32, let oldest = sentThumbnails.keys.first { sentThumbnails.removeValue(forKey: oldest) }
            sentThumbnails["\(outgoing.submission.target?.projectID ?? ""):\(outgoing.submission.id)"] = thumbnail
        }
        Task {
            do {
                try await library?.markTransmissionAttempted(outgoing.submission.id)
                guard !cancelledSubmissionIDs.contains(outgoing.submission.id), inFlight?.submission.id == outgoing.submission.id else { return }
                if !send(.submit(outgoing.submission)) { requeueInFlight() }
            } catch {
                notice = "Could not save the delivery attempt; your drawing was not sent."
                requeueInFlight()
            }
        }
    }

    /// Prototype ids a submission asks the agent to write.
    private static func requestedPrototypeIDs(_ submission: Submission) -> [String] {
        submission.attachments.compactMap {
            if case .prototypeRequest(let request) = $0 { return request.prototypeID }
            return nil
        }
    }

    private func receivePrototypes(_ message: CompanionMessage) {
        switch message {
        case .prototypes(let list):
            prototypes = list.prototypes
            let listed = Set(list.prototypes.map(\.id))
            prototypePages = prototypePages.filter { listed.contains($0.key) }
        case .prototype(let page):
            guard prototypes.contains(where: { $0.id == page.id }) else { return }
            prototypePages[page.id] = page
            if buildingPrototypeIDs.remove(page.id) != nil {
                arrivedPrototypeID = page.id
            }
        default:
            break
        }
    }

    func cancelQueuedSubmission(sourceID: String) {
        let cancelled = queuedSubmissions.filter { $0.sourceID == sourceID }
        queuedSubmissions.removeAll { $0.sourceID == sourceID }
        Task {
            do { for outgoing in cancelled { try await library?.removeRequest(outgoing.submission.id) } } catch { notice = library?.saveError }
        }
    }

    private func enqueue(_ outgoing: OutgoingSubmission) {
        guard !queuedSubmissions.contains(where: { $0.submission.id == outgoing.submission.id }) else { return }
        queuedSubmissions.append(outgoing)
    }

    /// A refused or interrupted sketch goes back to the front of the queue,
    /// unless a newer version of the same drawing is already waiting.
    private func requeueInFlight() {
        guard let pending = inFlight else { return }
        inFlight = nil
        submitting = false
        sentThumbnails.removeValue(forKey: "\(pending.submission.target?.projectID ?? ""):\(pending.submission.id)")
        guard !cancelledSubmissionIDs.contains(pending.submission.id) else { return }
        if !queuedSubmissions.contains(where: { $0.submission.id == pending.submission.id }) {
            queuedSubmissions.insert(pending, at: 0)
        }
    }

}

extension CompanionSession {
    func canDispatch(_ submission: Submission) -> Bool {
        let running = sessions.sessions.first(where: { $0.target == submission.target })?.isRunning
            ?? (submission.target == followedTarget ? transcript.isRunning : nil)
        return running != true || submission.workIntent?.mode.changesActiveTurn == true
    }

    private func flushQueuedSubmission() {
        guard !submitting, case .connected = link,
              let index = queuedSubmissions.firstIndex(where: { canDispatch($0.submission) }) else { return }
        submit(queuedSubmissions.remove(at: index))
    }

    /// Follows another project open on the Mac.
    func selectProject(_ id: String) {
        guard id != followedProjectID else { return }
        bindingRequest = nil
        pendingSelection = id
        clearProjectScopedState()
        sendPendingSelection()
    }

    /// Drops everything shown for the project this iPad stopped following.
    private func clearProjectScopedState() {
        transcript = TranscriptSnapshot(projectID: followedProjectID, conversationTitle: nil, isRunning: false, entries: [])
        question = nil
        sessions = CompanionSessionList(sessions: [], selected: nil)
        atlas = nil
        gallery = nil
        galleryRequestID = nil
        historyPage = nil
        historyRequestID = nil
        repositoryStatus = nil
        repositoryRequestID = nil
        prototypes = []
        prototypePages = [:]
        buildingPrototypeIDs = []
        arrivedPrototypeID = nil
        buildTurnStarted = false
    }

    private func sendPendingSelection() {
        guard let id = pendingSelection, case .open? = handshake, case .connected = link else { return }
        send(.selectProject(ProjectSelection(projectID: id)))
    }

    /// Asks for the selected project's atlas, now or as soon as the link is up.
    func requestAtlas(refresh: Bool = false) {
        guard case .open? = handshake, case .connected = link else {
            pendingAtlasRequest = AtlasRequest(refresh: refresh)
            return
        }
        pendingAtlasRequest = nil
        send(.requestAtlas(AtlasRequest(refresh: refresh)))
    }

    /// Answers the agent's open question; false when nothing was sent.
    @discardableResult
    func answer(_ text: String) -> Bool {
        guard let question, let target = question.target,
              sendAction(.control(CompanionControl(target: target, action: .answer(questionID: question.id, text: text)))) else { return false }
        return true
    }

    @discardableResult
    func answerChoices(_ indices: [Int], question: Question) -> Bool {
        guard self.question?.id == question.id, let target = question.target else { return false }
        return sendAction(.control(CompanionControl(target: target, action: .answerChoices(questionID: question.id, optionIndices: indices))))
    }

    private func autoConnectIfPaired() {
        guard case .browsing = link else { return }
        let candidates = hosts
        Task {
            for host in candidates where await Self.storedSecret(for: host.name) != nil {
                guard case .browsing = link else { return }
                connect(to: host)
                return
            }
        }
    }

    private func handle(_ event: CompanionConnection.Event, host: Host, hello: HandshakeMessage, connection: CompanionConnection) {
        guard connection === self.connection else { return }
        switch event {
        case .ready:
            // The Mac answered after all.
            if case .failed = link { link = .connecting(host.name) }
            if let frame = try? hello.encoded() { connection.send(frame: frame) }
        case .unreachable:
            if case .connecting = link { link = .failed(L10n.Pairing.unreachable(host.name)) }
        case .frame(let frame):
            receive(frame: frame, host: host, connection: connection)
        case .closed:
            self.connection = nil
            requeueInFlight()
            handshake = nil
            switch link {
            case .connected, .reconnecting:
                scheduleReconnect(to: host.name)
            case .connecting, .confirmCode:
                link = .failed(L10n.Pairing.connectFailed(host.name))
            default:
                break
            }
        }
    }

    private func receive(frame: Data, host: Host, connection: CompanionConnection) {
        switch handshake {
        case .awaitingServerHello(let key, let secret):
            switch try? HandshakeMessage.decode(frame) {
            case .serverHello(let server):
                guard let channel = try? SecureChannel(role: .device, ownKey: key, devicePublicKey: key.publicKey, hostPublicKey: server.publicKey, deviceSecret: secret),
                      let sealed = try? channel.seal(.hello(Hello(deviceName: UIDevice.current.name))) else {
                    return connection.close()
                }
                handshake = .open(channel)
                if secret == nil {
                    link = .confirmCode(host: server.hostName, code: channel.pairingCode)
                }
                connection.send(frame: sealed)
            case .rejected(let rejection):
                handleRejection(rejection, host: host)
            default:
                connection.close()
            }
        case .open(let channel):
            guard let message = try? channel.open(frame) else {
                // Until the Mac welcomes this iPad, it may refuse in the clear:
                // a resume under a secret the Mac no longer holds ends here.
                if !welcomed, case .rejected(let rejection)? = try? HandshakeMessage.decode(frame) {
                    return handleRejection(rejection, host: host)
                }
                return connection.close()
            }
            receive(message, host: host)
        case nil:
            connection.close()
        }
    }

    private func becomeConnected(_ welcome: Welcome) {
        reconnectAttempt = 0
        link = .connected(host: welcome.hostName, workspace: welcome.workspaceName)
        // Requests made while offline go out in the order they depend on:
        // the project first, then its atlas, then queued work.
        sendPendingSelection()
        if let pendingTarget { send(.selectSession(pendingTarget)) }
        resendWithdrawals()
        if let pending = pendingAtlasRequest {
            requestAtlas(refresh: pending.refresh)
        }
        flushQueuedSubmission()
    }

    private func handleRejection(_ rejection: Rejection, host: Host) {
        let previous = connection
        connection = nil
        handshake = nil
        previous?.close()
        if rejection.reason == .unknownDevice {
            // The Mac forgot this iPad: drop the stale secret and ask to pair.
            link = .connecting(host.name)
            let hostName = host.name
            Task {
                await Task.detached { DeviceSecretStore.remove(forHost: hostName) }.value
                guard case .connecting(hostName) = link else { return }
                open(host, secret: nil)
            }
        } else {
            link = .failed(rejection.detail)
        }
    }

    /// Retries a paired Mac with backoff (1, 2, 4 … 15 s), using the latest
    /// Bonjour result so a restarted IDE on a new port is found again.
    private func scheduleReconnect(to hostName: String, immediately: Bool = false) {
        reconnectTask?.cancel()
        // A binding belongs to the old connection. Keep its notebook and let
        // the person retry after reconnecting instead of waiting on a lost reply.
        bindingRequest = nil
        reconnectAttempt += 1
        link = .reconnecting(hostName)
        let delay = immediately ? 0 : min(15.0, pow(2.0, Double(reconnectAttempt - 1)))
        reconnectTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, case .reconnecting(let name) = self.link, name == hostName else { return }
            guard let host = self.hosts.first(where: { $0.name == hostName }) else {
                self.scheduleReconnect(to: hostName)
                return
            }
            let secret = await Self.storedSecret(for: host.name)
            guard !Task.isCancelled, case .reconnecting(host.name) = link else { return }
            guard let secret else { return connect(to: host) }
            open(host, secret: secret)
        }
    }

    private func receiveWelcome(_ welcome: Welcome, host: Host) {
        welcomed = true
        guard let secret = welcome.issuedSecret else {
            becomeConnected(welcome)
            return
        }
        // First pairing: keep the secret (off the main actor; the Keychain
        // can wait) and tell the Mac whether it was kept. The Mac records
        // the pairing on that answer, then goes live with a transcript;
        // the workbench opens on that transcript, not before.
        // This iPad asks to pair only when it holds no secret for this Mac
        // (`connect`, `handleRejection`), so the save replaces nothing.
        let hostName = host.name
        let live = connection
        Task {
            let stored = await Task.detached { DeviceSecretStore.save(secret, forHost: hostName) }.value
            // The link may have dropped during the save; the Mac then
            // undoes its half, so this half is dropped too.
            guard connection === live, live != nil else {
                if stored { await Task.detached { DeviceSecretStore.removeIfMatches(secret, forHost: hostName) }.value }
                return
            }
            send(.pairingStored(PairingStored(stored: stored)))
            if stored {
                awaitingLive = welcome
            } else {
                let previous = connection
                connection = nil
                handshake = nil
                previous?.close()
                link = .failed(L10n.Pairing.saveFailed)
            }
        }
    }

    private func receiveWorkspace(_ message: CompanionMessage) {
        switch message {
        case .projects(let list):
            let followed = followedProjectID
            projects = list
            // The Mac confirmed the choice, or the chosen project closed.
            if let pending = pendingSelection,
               list.selectedID == pending || !list.projects.contains(where: { $0.id == pending }) {
                pendingSelection = nil
            }
            // Another device or the Mac changed the followed project.
            if followedProjectID != followed { clearProjectScopedState() }
            // Work refused because its project was closed may send now.
            flushQueuedSubmission()
        case .atlas(let snapshot):
            atlas = snapshot
        default:
            break
        }
    }

    private func receiveTranscript(_ snapshot: TranscriptSnapshot) {
        transcript = snapshot
        if snapshot.isRunning {
            buildTurnStarted = !buildingPrototypeIDs.isEmpty
        } else if buildTurnStarted {
            buildTurnStarted = false
            buildingPrototypeIDs.removeAll()
        }
        if let welcome = awaitingLive {
            awaitingLive = nil
            becomeConnected(welcome)
        }
        flushQueuedSubmission()
    }

    func receive(_ message: CompanionMessage, host: Host) {
        // The one gate for project-scoped frames; see `projectScope`.
        guard message.admits(followedProjectID: followedProjectID) else { return }
        switch message {
        case .transcript(let snapshot):
            if let target = snapshot.target, let followed = followedTarget, target != followed { return }
        case .question(let question):
            if let target = question.target, let followed = followedTarget, target != followed { return }
        default: break
        }
        if receiveTransport(message, host: host) { return }
        receiveNotebook(message)
    }

    private func receiveTransport(_ message: CompanionMessage, host: Host) -> Bool {
        switch message {
        case .welcome(let welcome):
            receiveWelcome(welcome, host: host)
        case .rejected(let rejection):
            handleRejection(rejection, host: host)
        case .transcript(let snapshot):
            receiveTranscript(snapshot)
        case .question(let question):
            self.question = question
            library?.retainQuestion(question)
        case .questionCleared:
            if case .questionCleared(let cleared) = message, cleared.target == question?.target { question = nil }
        case .notice(let notice):
            self.notice = notice.text
        case .sessions(let list):
            sessions = list
            flushQueuedSubmission()
            if list.selected == pendingTarget { pendingTarget = nil }
        case .projects, .atlas:
            receiveWorkspace(message)
        case .prototypes, .prototype:
            receivePrototypes(message)
        default: return false
        }
        return true
    }

    private func receiveNotebook(_ message: CompanionMessage) {
        switch message {
        case .submissionAccepted(let receipt):
            receiveSubmissionReceipt(receipt)
        case .stopReceipt(let receipt):
            receiveStopReceipt(receipt)
        case .withdrawalReceipt(let receipt):
            receiveWithdrawalReceipt(receipt)
        case .illustration(let reply):
            guard reply.target == followedTarget else { return }
            do { try library?.retainIllustration(reply) } catch { notice = "The visual reply could not be read. The task is still usable." }
        case .gallery(let page):
            if page.requestID == galleryRequestID { gallery = page }
        case .historyPage(let page):
            if page.requestID == historyRequestID, page.target == followedTarget { historyPage = page }
        case .repositoryStatus(let status):
            if status.requestID == repositoryRequestID, status.target == followedTarget { repositoryStatus = status }
        case .taskBound(let binding):
            receiveBinding(binding)
        default: break
        }
    }

    private func receiveSubmissionReceipt(_ receipt: SubmissionReceipt) {
        if cancelledSubmissionIDs.contains(receipt.submissionID) {
            receiveCancelledAcceptance(receipt)
            return
        }
        guard receipt.submissionID == inFlight?.submission.id else { return }
        guard receipt.accepted else { requeueInFlight(); return }
        if let scope = inFlight?.submission.target, scope == followedTarget,
           let acceptedTarget = receipt.target, acceptedTarget.projectID == scope.projectID {
            pendingTarget = acceptedTarget
        }
        Task {
            do { try await library?.removeRequest(receipt.submissionID, accepted: true, acceptedTarget: receipt.target) } catch { notice = library?.saveError }
        }
        inFlight?.onAccepted?()
        lastAcceptedSourceID = inFlight?.sourceID
        if let submission = inFlight?.submission, submission.projectID == followedProjectID {
            buildingPrototypeIDs.formUnion(Self.requestedPrototypeIDs(submission))
        }
        inFlight = nil
        submitting = false
        lastSubmissionID = receipt.submissionID
        flushQueuedSubmission()
    }

    private func receiveCancelledAcceptance(_ receipt: SubmissionReceipt) {
        if receipt.accepted,
           let original = library?.outbox.first(where: { $0.submission.id == receipt.submissionID })?.submission.target,
           original == followedTarget, let accepted = receipt.target, accepted.projectID == original.projectID {
            pendingTarget = accepted
        }
        Task {
            do {
                try await library?.removeRequest(receipt.submissionID, accepted: receipt.accepted, acceptedTarget: receipt.target)
                resendWithdrawals()
            } catch { notice = library?.saveError }
        }
    }

    private func receiveStopReceipt(_ receipt: CompanionStopReceipt) {
        guard library?.pendingStops.contains(where: { $0.id == receipt.controlID && $0.target == receipt.target }) == true else { return }
        if receipt.status == .unavailable {
            notice = "That task is unavailable. Stop remains saved until its owner can be checked."
        } else {
            Task {
                do {
                    try await library?.resolveStop(receipt.controlID)
                    flushQueuedSubmission()
                } catch { notice = library?.saveError }
            }
        }
    }

    private func receiveWithdrawalReceipt(_ receipt: WithdrawalReceipt) {
        guard cancelledSubmissionIDs.contains(receipt.submissionID) else { return }
        if receipt.status == .unresolved {
            notice = receipt.detail ?? "Stop is still being reconciled; your request will not be resent."
        } else {
            Task {
                do {
                    if receipt.status == .stopRequested {
                        try await library?.removeRequest(receipt.submissionID, accepted: true, acceptedTarget: receipt.target)
                    }
                    try await library?.resolveWithdrawal(receipt.submissionID)
                    cancelledSubmissionIDs.remove(receipt.submissionID)
                } catch { notice = library?.saveError }
            }
        }
    }

    private func receiveBinding(_ binding: CompanionTaskBinding) {
        guard binding.requestID == bindingRequest?.id, bindingRequest?.notebookID == binding.notebookID else { return }
        bindingRequest = nil
        let previousTarget = library?.sketches.first(where: { $0.id == binding.notebookID })?.target
        guard library?.canBind(binding.notebookID, to: binding.target) == true,
              previousTarget == binding.target || !hasPendingWork(for: previousTarget) else { return }
        notice = nil
        library?.apply(binding)
        if library?.selectedID == binding.notebookID {
            pendingTarget = binding.target
            pendingSelection = binding.target.projectID
        }
    }
}
