import AppKit
import BurinCompanionKit
import BurinCore
import Combine
import CryptoKit
import Foundation
import Network
import Security

/// The IDE end of the companion link. Advertises over Bonjour while enabled,
/// pairs devices by numeric comparison, feeds sketches into the bound
/// conversation, and streams that conversation back. Every frame after the
/// two-message handshake is sealed by `SecureChannel`. The device holds no
/// agent policy: everything it sends lands on the same `ConversationManager`
/// paths the IDE's own composer uses.
@MainActor
final class CompanionBridge: ObservableObject {
    static let shared = CompanionBridge()

    /// A device asking to pair, waiting for the person to compare codes.
    struct PairingRequest: Identifiable, Equatable {
        let id: ObjectIdentifier
        let deviceName: String
        let code: String
    }

    @Published private(set) var isEnabled = false
    @Published private(set) var listenerState = "Off"
    /// New devices may ask to pair until this instant.
    @Published private(set) var pairingOpenUntil: Date?
    @Published private(set) var pairingRequests: [PairingRequest] = []
    /// Device IDs with a live session; names can repeat across devices.
    @Published private(set) var connectedDeviceIDs: Set<String> = []
    @Published private(set) var pairedDevices: [CompanionDeviceStore.Device] = []

    private(set) var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private weak var conversation: ConversationManager?
    private var conversationObservers: [ObjectIdentifier: Set<AnyCancellable>] = [:]
    private var replyWork: [ObjectIdentifier: (hash: String, task: Task<Void, Never>)] = [:]
    private var snapshotScheduled = false
    private let store: CompanionDeviceStore
    private let workspaces = CompanionWorkspaces()
    private let prototypes = CompanionPrototypes()

    private final class Client {
        let connection: CompanionConnection
        var deviceID: String?
        var phase: CompanionClientPhase = .awaitingClientHello
        var followedTarget: CompanionTarget?
        var interpretation: (submissionID: String, task: Task<Void, Never>)?
        var publishedReplies: Set<String> = []
        var loadedReplyTarget: CompanionTarget?
        var galleryTask: Task<Void, Never>?
        var repositoryTask: Task<Void, Never>?
        var gallery: CompanionGallery?
        var selectionGeneration: UInt64 = 0
        init(connection: CompanionConnection) { self.connection = connection }

        func cancelWork() {
            interpretation?.task.cancel()
            galleryTask?.cancel()
            repositoryTask?.cancel()
            selectionGeneration += 1
            followedTarget = nil
        }

        var activeChannel: SecureChannel? {
            if case .active(let channel, _) = phase { return channel }
            return nil
        }

        var deviceName: String? {
            if case .active(_, let name) = phase { return name }
            return nil
        }
    }

    init(store: CompanionDeviceStore = CompanionDeviceStore()) {
        self.store = store
        pairedDevices = store.devices()
        prototypes.onChange = { [weak self] list, changed in
            self?.broadcast(.prototypes(list))
            changed.forEach { self?.broadcast(.prototype($0)) }
        }
        if UserDefaults.standard.bool(forKey: Self.enabledKey) {
            enable()
        }
    }

    private static let enabledKey = "companion.enabled"

    // MARK: - Lifecycle

    func enable() {
        guard FeatureFlags.shared.isVisible(.ipadCompanion) else { return }
        guard listener == nil else { return }
        do {
            let listener = try NWListener(using: CompanionConnection.parameters())
            listener.service = NWListener.Service(name: Host.current().localizedName ?? "Burin Code", type: CompanionWire.bonjourType)
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.listenerState = Self.describe(state) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: .main)
            self.listener = listener
            isEnabled = true
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
        } catch {
            listenerState = "Could not listen: \(error.localizedDescription)"
        }
    }

    func disable() {
        listener?.cancel()
        listener = nil
        for key in Array(clients.keys) { retireClient(key) }
        replyWork.values.forEach { $0.task.cancel() }
        replyWork.removeAll()
        connectedDeviceIDs = []
        pairingOpenUntil = nil
        pairingRequests = []
        isEnabled = false
        listenerState = "Off"
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
    }

    /// Opens a five-minute window in which new devices may ask to pair.
    func beginPairing() {
        guard FeatureFlags.shared.isVisible(.ipadCompanion) else { return }
        enable()
        pairingOpenUntil = Date().addingTimeInterval(300)
    }

    private var pairingIsOpen: Bool {
        (pairingOpenUntil ?? .distantPast) > Date()
    }

    /// The person confirmed both screens show the same code.
    func approvePairing(_ request: PairingRequest) {
        pairingRequests.removeAll { $0.id == request.id }
        guard let client = clients[request.id],
              case .awaitingApproval(let channel, let deviceID, let deviceName) = client.phase else { return }
        var secret = Data(count: 32)
        let status = secret.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        let store = store
        let issued = secret
        let generated = status == errSecSuccess
        Task {
            // The credential store can wait on a system prompt; keep the UI live.
            // Staged beside any earlier pairing of this device, which stays
            // usable until the device confirms it kept the new secret.
            let saved = await Task.detached { generated && store.stage(deviceID: deviceID, secret: issued) }.value
            // The device may have dropped while the secret was being stored:
            // a pairing it never received is dropped, and the window stays open.
            guard clients[request.id] === client else {
                if saved { await Task.detached { store.discardStaged(deviceID: deviceID, secret: issued) }.value }
                return
            }
            guard saved else {
                send(.rejected(Rejection(reason: .pairingDenied, detail: "This Mac could not store the pairing. Try again.")), over: channel, to: client, thenClose: true)
                return
            }
            client.phase = .awaitingStoredConfirmation(channel, deviceID: deviceID, deviceName: deviceName, secret: issued)
            let workspace = conversation.flatMap(Self.workspaceName)
            send(.welcome(Welcome(hostName: Self.hostName, workspaceName: workspace, issuedSecret: issued)), over: channel, to: client)
        }
    }

    func denyPairing(_ request: PairingRequest) {
        pairingRequests.removeAll { $0.id == request.id }
        guard let client = clients[request.id], case .awaitingApproval(let channel, _, _) = client.phase else { return }
        send(.rejected(Rejection(reason: .pairingDenied, detail: "Pairing was declined on the Mac.")), over: channel, to: client, thenClose: true)
    }

    /// Unpairs a device and drops any live connection it holds, so
    /// revocation takes effect immediately rather than at its next reconnect.
    func forget(deviceID: String) {
        store.remove(deviceID: deviceID)
        pairedDevices = store.devices()
        for (key, client) in clients where client.deviceID == deviceID {
            retireClient(key)
        }
        refreshConnectedDevices()
    }

    /// The editor window whose conversation the iPad follows. The most
    /// recently shown window wins.
    func bind(_ conversation: ConversationManager) {
        workspaces.register(conversation)
        self.conversation = conversation
        prototypes.watch(projectRoot: conversation.projectRoot)
        let key = ObjectIdentifier(conversation)
        guard conversationObservers[key] == nil else { scheduleSnapshot(); return }
        var observers = Set<AnyCancellable>()
        conversation.transcriptStore.objectWillChange
            .merge(with: conversation.tree.objectWillChange, conversation.runtimeState.objectWillChange)
            .sink { [weak self] _ in self?.scheduleSnapshot() }
            .store(in: &observers)
        conversation.questionState.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.publishQuestion() } }
            .store(in: &observers)
        conversationObservers[key] = observers
        scheduleSnapshot()
        publishQuestion()
    }

    // MARK: - Connections

    private func retireClient(_ key: ObjectIdentifier) {
        guard let client = clients.removeValue(forKey: key) else { return }
        client.cancelWork()
        // An unconfirmed pairing never replaced its earlier device secret.
        if case .awaitingStoredConfirmation(_, let deviceID, _, let secret) = client.phase {
            discardStaged(deviceID: deviceID, secret: secret)
        }
        pairingRequests.removeAll { $0.id == key }
        client.connection.close()
    }

    private func accept(_ nwConnection: NWConnection) {
        let connection = CompanionConnection(connection: nwConnection)
        let client = Client(connection: connection)
        let key = ObjectIdentifier(connection)
        clients[key] = client
        connection.start { [weak self] event in
            Task { @MainActor in self?.handle(event, key: key) }
        }
    }

    private func handle(_ event: CompanionConnection.Event, key: ObjectIdentifier) {
        guard let client = clients[key] else { return }
        switch event {
        case .ready, .unreachable:
            break
        case .closed:
            retireClient(key)
            refreshConnectedDevices()
        case .frame(let frame):
            receive(frame, from: client, key: key)
        }
    }

    /// Advances one connection through the handshake, then routes its sealed
    /// messages. Any frame that does not fit the current phase, or does not
    /// open under the session keys, ends the connection.
    private func receive(_ frame: Data, from client: Client, key: ObjectIdentifier) {
        switch client.phase {
        case .awaitingClientHello:
            guard case .clientHello(let hello)? = try? HandshakeMessage.decode(frame) else {
                return client.connection.close()
            }
            startSession(client, hello: hello)
        case .awaitingSealedHello(let channel, let deviceID, let pairing):
            guard case .hello(let hello)? = try? channel.open(frame) else {
                // A resume that does not open under this device's secret holds
                // a different one. Saying so, in the clear like any handshake
                // refusal, sends the device to pair again instead of retrying.
                guard !pairing, let refusal = try? HandshakeMessage.rejected(Rejection(reason: .unknownDevice, detail: "This iPad's pairing no longer matches this Mac. Pair it again.")).encoded() else {
                    return client.connection.close()
                }
                return client.connection.send(frame: refusal, thenClose: true)
            }
            if pairing {
                client.phase = .awaitingApproval(channel, deviceID: deviceID, deviceName: hello.deviceName)
                pairingRequests.append(PairingRequest(id: key, deviceName: hello.deviceName, code: channel.pairingCode))
            } else {
                store.touch(deviceID: deviceID)
                activate(client, channel: channel, deviceName: hello.deviceName, issuedSecret: nil)
            }
        case .awaitingApproval:
            client.connection.close()
        case .awaitingStoredConfirmation(let channel, let deviceID, let deviceName, let secret):
            guard case .pairingStored(let answer)? = try? channel.open(frame) else {
                return client.connection.close()
            }
            guard answer.stored else {
                discardStaged(deviceID: deviceID, secret: secret)
                return client.connection.close()
            }
            // The device kept the secret, so it replaces any earlier pairing
            // even if the link drops while the Mac records it.
            client.phase = .committingPairing
            let store = store
            Task {
                let committed = await Task.detached { store.commitStaged(deviceID: deviceID, name: deviceName, secret: secret) }.value
                pairedDevices = store.devices()
                guard clients.values.contains(where: { $0 === client }) else { return }
                guard committed else {
                    send(.rejected(Rejection(reason: .pairingDenied, detail: "This Mac could not store the pairing. Try again.")), over: channel, to: client, thenClose: true)
                    return
                }
                pairingOpenUntil = nil
                goLive(client, channel: channel, deviceName: deviceName)
            }
        case .committingPairing:
            client.connection.close()
        case .active(let channel, _):
            guard let message = try? channel.open(frame) else {
                return client.connection.close()
            }
            route(message, from: client, over: channel)
        }
    }

    private func startSession(_ client: Client, hello: HandshakeMessage.ClientHello) {
        func refuse(_ reason: Rejection.Reason, _ detail: String) {
            guard let frame = try? HandshakeMessage.rejected(Rejection(reason: reason, detail: detail)).encoded() else {
                return client.connection.close()
            }
            client.connection.send(frame: frame, thenClose: true)
        }
        guard hello.protocolVersion == CompanionWire.protocolVersion else {
            return refuse(.unsupportedVersion, "Update the Burin iPad app and Burin Code to the same version.")
        }
        switch hello.mode {
        case .resume:
            // Known before the lookup, so Forget during it closes this client.
            client.deviceID = hello.deviceID
            let store = store
            Task {
                // The credential store can wait on a system prompt; keep the UI live.
                let stored = await Task.detached { store.secret(deviceID: hello.deviceID) }.value
                // Closed or forgotten while the lookup ran: answer nothing.
                guard clients.values.contains(where: { $0 === client }), case .awaitingClientHello = client.phase else { return }
                guard let stored else {
                    return refuse(.unknownDevice, "This iPad is no longer paired with this Mac. Pair it again.")
                }
                answer(client, hello: hello, secret: stored)
            }
        case .pair:
            guard pairingIsOpen else {
                return refuse(.pairingClosed, "On your Mac, choose AI ▸ Pair iPad, then try again.")
            }
            answer(client, hello: hello, secret: nil)
        }
    }

    /// Sends `ServerHello` and derives this connection's session keys.
    private func answer(_ client: Client, hello: HandshakeMessage.ClientHello, secret: Data?) {
        let hostKey = HandshakeKey()
        guard let channel = try? SecureChannel(role: .host, ownKey: hostKey, devicePublicKey: hello.publicKey, hostPublicKey: hostKey.publicKey, deviceSecret: secret),
              let serverHello = try? HandshakeMessage.serverHello(.init(publicKey: hostKey.publicKey, hostName: Self.hostName)).encoded() else {
            return client.connection.close()
        }
        client.deviceID = hello.deviceID
        client.phase = .awaitingSealedHello(channel, deviceID: hello.deviceID, pairing: hello.mode == .pair)
        client.connection.send(frame: serverHello)
    }

    private func discardStaged(deviceID: String, secret: Data) {
        let store = store
        Task.detached { store.discardStaged(deviceID: deviceID, secret: secret) }
    }

    private func activate(_ client: Client, channel: SecureChannel, deviceName: String, issuedSecret: Data?) {
        let workspace = conversation.flatMap(Self.workspaceName)
        send(.welcome(Welcome(hostName: Self.hostName, workspaceName: workspace, issuedSecret: issuedSecret)), over: channel, to: client)
        goLive(client, channel: channel, deviceName: deviceName)
    }

    /// Marks the device live and sends it the conversation.
    private func goLive(_ client: Client, channel: SecureChannel, deviceName: String) {
        client.phase = .active(channel, deviceName: deviceName)
        client.followedTarget = conversation?.companionTarget
        refreshConnectedDevices()
        send(.projects(workspaces.projectList(selected: conversation)), over: channel, to: client)
        send(.sessions(workspaces.sessionList(selected: conversation)), over: channel, to: client)
        send(.transcript(snapshot(conversation)), over: channel, to: client)
        if let question = currentQuestion(conversation) {
            send(.question(question), over: channel, to: client)
        }
        Task {
            let (list, pages) = await prototypes.snapshot()
            guard clients.values.contains(where: { $0 === client }) else { return }
            send(.prototypes(list), over: channel, to: client)
            pages.forEach { send(.prototype($0), over: channel, to: client) }
        }
    }

    private func send(_ message: CompanionMessage, over channel: SecureChannel, to client: Client, thenClose: Bool = false) {
        guard let frame = try? channel.seal(message) else { return }
        client.connection.send(frame: frame, thenClose: thenClose)
    }

    private static var hostName: String { Host.current().localizedName ?? "Mac" }

    /// Project choice and atlas requests need no bound conversation.
    /// Returns whether `message` was one of them.
}

extension CompanionBridge {
    private func routeWorkspace(_ message: CompanionMessage, from client: Client, over channel: SecureChannel) -> Bool {
        switch message {
        case .selectProject(let selection):
            client.selectionGeneration += 1
            if let chosen = workspaces.conversation(forProject: selection.projectID) {
                client.followedTarget = chosen.companionTarget
            }
            publishProjects(force: true)
            publishClient(client)
            return true
        case .selectSession(let target):
            client.selectionGeneration += 1
            client.followedTarget = target
            client.interpretation?.task.cancel()
            Task {
                do {
                    guard let loaded = try await workspaces.loadConversation(for: target) else {
                        send(.notice(Notice(text: "That task is unavailable. Your notebook remains saved; select an open task to reattach.")), over: channel, to: client)
                        return
                    }
                    guard client.followedTarget == target else { return }
                    bind(loaded)
                    publishProjects(force: true)
                    publishClient(client)
                } catch {
                    send(.notice(Notice(text: "Could not reopen that task: \(error.localizedDescription)")), over: channel, to: client)
                }
            }
            return true
        case .requestAtlas(let request):
            let projectRoot = selectedConversation(client)?.projectRoot ?? ""
            guard !projectRoot.isEmpty else {
                send(.atlas(AtlasSnapshot(projectID: nil, state: .unavailable, detail: "Open a project in Burin Code on your Mac.")), over: channel, to: client)
                return true
            }
            Task {
                await CompanionWorkspaces.serveAtlas(projectRoot: projectRoot, refresh: request.refresh) { snapshot in
                    guard self.clients.values.contains(where: { $0 === client }) else { return }
                    self.send(.atlas(snapshot), over: channel, to: client)
                }
            }
            return true
        default:
            return false
        }
    }

    /// Starts a submission's turn in the project it was made for. When that
    /// project or any conversation is missing, or a turn can't start now, the
    /// device keeps it queued instead of believing it was sent.
    private func routeSubmission(_ submission: Submission, from client: Client, over channel: SecureChannel) {
        func refuse(_ text: String) {
            send(.notice(Notice(text: text)), over: channel, to: client)
            send(.submissionAccepted(SubmissionReceipt(submissionID: submission.id, accepted: false)), over: channel, to: client)
        }
        let request: CompanionSubmissionRequest
        do { request = try CompanionSubmissionRequest(submission) } catch { return refuse(error.localizedDescription) }
        let scope = request.target
        guard workspaces.conversation(forProject: scope.projectID) != nil else {
            return refuse("This drawing's task is no longer open on your Mac. Select its task before sending.")
        }
        let initialOwner = workspaces.conversation(for: scope)
        let receipt: (Bool) -> Void = { admitted in
            if !admitted {
                self.send(.notice(Notice(text: "The Mac could not confirm this turn in its saved session. Your drawing remains queued.")), over: channel, to: client)
            }
            self.confirmSubmission(submission, accepted: admitted, target: initialOwner?.companionTarget ?? scope, client: client, channel: channel)
        }
        let pending = request.admit(to: initialOwner, ownerIsCurrent: { self.workspaces.conversation(for: scope) === initialOwner }, onCanonicalAcceptance: receipt)
        Task {
            switch await pending.value {
            case .saved(let recovered):
                confirmSubmission(submission, accepted: true, target: recovered, client: client, channel: channel)
            case .started: break
            case .refused(let text):
                refuse(text)
            }
        }
    }

    private func confirmSubmission(_ submission: Submission, accepted: Bool, target: CompanionTarget, client: Client, channel: SecureChannel) {
        if accepted {
            if case .session(let sessionID) = target.conversation,
               let notebook = submission.workIntent?.anchors.first(where: { $0.kind == "notebook" }),
               let notebookID = UUID(uuidString: notebook.id) {
                do { try CompanionGalleryService.adoptCanonicalSession(notebookID: notebookID, projectID: target.projectID, sessionID: sessionID) } catch { send(.notice(Notice(text: "Your drawing was accepted, but its work shelf link could not be saved: \(error.localizedDescription)")), over: channel, to: client) }
            }
            if client.followedTarget == submission.target { client.followedTarget = target }
        }
        send(.submissionAccepted(SubmissionReceipt(submissionID: submission.id, accepted: accepted, target: target)), over: channel, to: client)
        if accepted, client.followedTarget == target, workspaces.conversation(for: target) == nil {
            Task {
                do {
                    guard let manager = try await workspaces.loadConversation(for: target), client.followedTarget == target else { return }
                    bind(manager)
                    publishClient(client)
                } catch { send(.notice(Notice(text: "The drawing is saved, but its task could not be reopened: \(error.localizedDescription)")), over: channel, to: client) }
            }
        }
    }

    private func route(_ message: CompanionMessage, from client: Client, over channel: SecureChannel) {
        if routeWorkspace(message, from: client, over: channel) { return }
        switch message {
        case .requestRepositoryStatus(let request): routeRepository(request, client: client, channel: channel)
        case .withdraw(let withdrawal): routeWithdrawal(withdrawal, client: client, channel: channel)
        case .requestHistory(let request): routeHistory(request, client: client, channel: channel)
        case .searchGallery(let query): routeGallery(query, client: client, channel: channel)
        case .openWorkItem(let request): routeWorkItem(request, client: client, channel: channel)
        case .submit(let submission): routeSubmission(submission, from: client, over: channel)
        case .interpret(let submission): routeInterpretation(submission, client: client, channel: channel)
        case .control(let control): routeControl(control, client: client, channel: channel)
        default: break
        }
    }

    private func routeRepository(_ request: CompanionRepositoryRequest, client: Client, channel: SecureChannel) {
            guard client.followedTarget == request.target, let owner = workspaces.conversation(for: request.target) else {
                send(.repositoryStatus(.init(requestID: request.id, target: request.target, error: "This task is not open on your Mac.")), over: channel, to: client)
                return
            }
            client.repositoryTask?.cancel()
            client.repositoryTask = Task {
                let status = await CompanionRepositoryService.read(request, conversation: owner)
                guard !Task.isCancelled, client.followedTarget == request.target else { return }
                send(.repositoryStatus(status), over: channel, to: client)
            }
    }

    private func routeWithdrawal(_ withdrawal: SubmissionWithdrawal, client: Client, channel: SecureChannel) {
            let submission = withdrawal.submission
            guard let request = try? CompanionSubmissionRequest(submission) else {
                send(.withdrawalReceipt(.init(submissionID: submission.id, status: .unresolved, detail: "Invalid request identity.")), over: channel, to: client)
                return
            }
            let reconciliation = request.withdraw(in: workspaces)
            if client.interpretation?.submissionID == submission.id { client.interpretation?.task.cancel() }
            Task {
                send(.withdrawalReceipt(await reconciliation.value), over: channel, to: client)
            }
    }

    private func routeHistory(_ request: CompanionHistoryRequest, client: Client, channel: SecureChannel) {
            guard request.target == client.followedTarget,
                  let history = workspaces.conversation(for: request.target)?.chatHistory,
                  case .session(let sessionID) = request.target.conversation else {
                send(.historyPage(.init(requestID: request.id, target: request.target, entries: [], hasMore: false, sourceTruncated: false, error: "Select an open saved task to read its history.")), over: channel, to: client)
                return
            }
            Task {
                do {
                    let reader = try await CompanionWorkspaces.canonicalClient(projectRoot: request.target.projectID)
                    let timeline = try await reader.fetchCanonicalSessionTimeline(sessionID: sessionID, limit: 4096)
                    guard client.followedTarget == request.target else { return }
                    let saved = history.savedMessages(from: timeline.nodes)
                    let entries = history.restoreEntries(from: saved).compactMap(CompanionTranscriptProjector.entry)
                    let page = try CompanionTranscriptProjector.savedPage(request, entries: entries, sourceTruncated: timeline.coverage.truncated)
                    send(.historyPage(page), over: channel, to: client)
                } catch {
                    send(.historyPage(.init(requestID: request.id, target: request.target, entries: [], hasMore: false, sourceTruncated: false, error: "Saved history could not be read: \(error.localizedDescription)")), over: channel, to: client)
                }
            }
    }

    private func routeGallery(_ query: CompanionGalleryQuery, client: Client, channel: SecureChannel) {
            guard workspaces.conversation(forProject: query.projectID) != nil else { return }
            client.galleryTask?.cancel()
            client.galleryTask = Task {
                let gallery = await CompanionGalleryService.search(query, workspaces: workspaces)
                guard !Task.isCancelled else { return }
                client.gallery = gallery
                send(.gallery(gallery), over: channel, to: client)
            }
    }

    private func routeWorkItem(_ request: CompanionOpenWorkItem, client: Client, channel: SecureChannel) {
            client.selectionGeneration += 1
            let generation = client.selectionGeneration
            let item = request.itemID.flatMap { id in client.gallery?.items.first { $0.id == id && $0.projectID == request.projectID } }
            guard request.itemID == nil || item != nil else {
                send(.notice(Notice(text: "Refresh the work shelf before opening that item.")), over: channel, to: client)
                return
            }
            guard item?.target != nil || (item?.state != .inFlight && item?.state != .unknown) else {
                send(.notice(Notice(text: "That issue already has work underway, or its ownership could not be checked. Open its source before starting another task.")), over: channel, to: client)
                return
            }
            Task {
                do {
                    let manager: ConversationManager?
                    if let target = item?.target { manager = try await workspaces.loadConversation(for: target) } else { manager = workspaces.newConversation(projectID: request.projectID) }
                    guard client.selectionGeneration == generation, let manager else { return }
                    let binding = try CompanionGalleryService.bind(request, item: item, manager: manager)
                    bind(manager)
                    client.followedTarget = manager.companionTarget
                    send(.taskBound(binding), over: channel, to: client)
                    publishProjects(force: true)
                    publishClient(client)
                } catch { send(.notice(Notice(text: "Could not open this task: \(error.localizedDescription)")), over: channel, to: client) }
            }
    }

    private func routeInterpretation(_ submission: Submission, client: Client, channel: SecureChannel) {
            guard let target = submission.target, let selected = workspaces.conversation(for: target),
                  selected.companionTarget == client.followedTarget || target == client.followedTarget else { return }
            client.interpretation?.task.cancel()
            let task = Task {
                do {
                    let reply = try await CompanionNotebookService.draw(submission: submission, conversation: selected)
                    guard !Task.isCancelled, client.followedTarget == target else { return }
                    send(.illustration(reply), over: channel, to: client)
                } catch where Task.isCancelled { return } catch { send(.notice(Notice(text: error.localizedDescription)), over: channel, to: client) }
            }
            client.interpretation = (submission.id, task)
    }

    private func routeControl(_ control: CompanionControl, client: Client, channel: SecureChannel) {
            if case .stop = control.action {
                if client.followedTarget == control.target { client.interpretation?.task.cancel() }
                let status: CompanionStopReceipt.Status
                if let target = workspaces.conversation(for: control.target), let executionID = control.executionID {
                    status = target.cancelCurrentOperation(ifExecutionID: executionID) ? .requested : .superseded
                } else { status = .unavailable }
                send(.stopReceipt(.init(controlID: control.id, target: control.target, status: status)), over: channel, to: client)
                return
            }
            guard let target = workspaces.conversation(for: control.target) else {
                send(.notice(Notice(text: "That action names a task that is no longer open.")), over: channel, to: client)
                return
            }
            switch control.action {
            case .stop: break // handled with its execution receipt above
            case .steer(let text):
                guard target.canSteerActiveRun else {
                    send(.notice(Notice(text: "This task is not accepting corrections. Send a new notebook turn.")), over: channel, to: client)
                    return
                }
                target.sendMidTurnSteering(text, entryID: control.id)
            case .answer(let id, let text):
                if let pending = target.pendingPlannerQuestion, id == pending.id.uuidString {
                    guard pending.request.accepts(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                        send(.notice(Notice(text: "This question takes only its choices. Choose one of them.")), over: channel, to: client)
                        return
                    }
                    target.submitPlannerAnswer(entryID: pending.id, answer: text)
                } else {
                    send(.notice(Notice(text: "That question has already changed. Answer the current question.")), over: channel, to: client)
                }
            case .answerChoices(let id, let indices):
                guard let pending = target.pendingPlannerQuestion, id == pending.id.uuidString,
                      !indices.isEmpty, Set(indices).count == indices.count,
                      pending.request.multiple || indices.count == 1,
                      indices.allSatisfy({ pending.request.options.indices.contains($0) }) else {
                    send(.notice(Notice(text: "Those marks do not answer the current question. Choose one clear option, or use the text answer.")), over: channel, to: client)
                    return
                }
                target.submitPlannerAnswer(entryID: pending.id, answer: indices.sorted().map { pending.request.options[$0] }.joined(separator: "; "))
            }
    }

}

extension CompanionBridge {

    private func broadcast(_ message: CompanionMessage) {
        for client in clients.values {
            guard let channel = client.activeChannel else { continue }
            guard message.admits(followedProjectID: client.followedTarget?.projectID) else { continue }
            send(message, over: channel, to: client)
        }
    }

    private func refreshConnectedDevices() {
        connectedDeviceIDs = Set(clients.values.filter { $0.deviceName != nil }.compactMap(\.deviceID))
    }

    // MARK: - Projection

    private func scheduleSnapshot() {
        guard !snapshotScheduled else { return }
        snapshotScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.snapshotScheduled = false
            self.publishProjects()
            // A window can open a folder after it was bound.
            self.prototypes.watch(projectRoot: self.conversation?.projectRoot ?? "")
            guard self.clients.values.contains(where: { $0.activeChannel != nil }) else { return }
            self.clients.values.forEach { self.publishClient($0) }
        }
    }

    /// Sends the project list when it changed, or always with `force`.
    /// Devices admit a project's atlas and prototypes only once the list
    /// names it as followed, so this goes out before any of them.
    private func publishProjects(force: Bool = false) {
        for client in clients.values {
            guard let channel = client.activeChannel else { continue }
            let selected = selectedConversation(client)
            send(.projects(workspaces.projectList(selected: selected)), over: channel, to: client)
            send(.sessions(workspaces.sessionList(selected: selected)), over: channel, to: client)
        }
    }

    private func snapshot(_ conversation: ConversationManager?) -> TranscriptSnapshot {
        guard let conversation else {
            return TranscriptSnapshot(projectID: nil, conversationTitle: nil, isRunning: false, entries: [])
        }
        return TranscriptSnapshot(
            projectID: conversation.companionTarget.projectID,
            conversationTitle: Self.workspaceName(conversation),
            isRunning: conversation.isProcessing || conversation.admittingTurn,
            entries: CompanionTranscriptProjector.entries(for: conversation),
            status: conversation.isProcessing ? conversation.agentProgress?.description : nil,
            startedAt: conversation.isProcessing ? conversation.agentProgress?.startTime : nil,
            target: conversation.companionTarget,
            executionID: (conversation.isProcessing || conversation.admittingTurn) ? conversation.executionGeneration : nil
        )
    }

    private func currentQuestion(_ conversation: ConversationManager?) -> BurinCompanionKit.Question? {
        guard let conversation else { return nil }
        if let pending = conversation.pendingPlannerQuestion,
           let entry = conversation.entries.first(where: { $0.id == pending.id }) {
            return Question(projectID: conversation.companionTarget.projectID, id: pending.id.uuidString, text: entry.text, options: pending.request.options, target: conversation.companionTarget, multiple: pending.request.multiple)
        }
        return nil
    }

    private func publishQuestion() {
        clients.values.forEach { publishClient($0) }
    }

    private func selectedConversation(_ client: Client) -> ConversationManager? {
        client.followedTarget.flatMap { workspaces.conversation(for: $0) }
    }

    private func publishClient(_ client: Client) {
        guard let channel = client.activeChannel else { return }
        let selected = selectedConversation(client)
        client.followedTarget = selected?.companionTarget ?? client.followedTarget
        send(.transcript(snapshot(selected)), over: channel, to: client)
        if let target = client.followedTarget, client.loadedReplyTarget != target {
            do {
                for reply in try CompanionNotebookService.cachedReplies(for: target) where !client.publishedReplies.contains(reply.id) {
                    send(.illustration(reply), over: channel, to: client)
                    client.publishedReplies.insert(reply.id)
                }
                client.loadedReplyTarget = target
            } catch {
                send(.notice(Notice(text: "Saved visual replies could not be read: \(error.localizedDescription)")), over: channel, to: client)
            }
        }
        if let question = currentQuestion(selected) {
            send(.question(question), over: channel, to: client)
        } else {
            send(.questionCleared(QuestionCleared(projectID: client.followedTarget?.projectID, target: client.followedTarget)), over: channel, to: client)
        }
    }

    // MARK: - Helpers

    func publishRecap(_ recap: HarnSessionRecapSnapshot, for conversation: ConversationManager) {
        let target = conversation.companionTarget
        guard case .session(let sessionID) = target.conversation, sessionID == recap.sessionId,
              let entry = conversation.entries.last(where: { $0.kind == .userMessage && $0.userTurnContent != nil }),
              let content = entry.userTurnContent else { return }
        let interested = clients.values.filter { client in
            guard let followed = client.followedTarget else { return false }
            return followed == target || workspaces.conversation(for: followed) === conversation
        }
        guard !interested.isEmpty else { return }
        let owner = ObjectIdentifier(conversation)
        guard let submission = try? CompanionNotebookService.submission(from: content, target: target, id: entry.id.uuidString),
              let variant = try? CompanionNotebookService.replyVariant(submission: submission, conversation: conversation, recap: recap) else {
            for client in interested {
                if let channel = client.activeChannel { send(.notice(Notice(text: "The original drawing is unavailable. It has not been regenerated.")), over: channel, to: client) }
            }
            return
        }
        guard replyWork[owner]?.hash != variant else { return }
        replyWork[owner]?.task.cancel()
        let task = Task {
            defer {
                if replyWork[owner]?.hash == variant { replyWork.removeValue(forKey: owner) }
            }
            do {
                let reply = try await CompanionNotebookService.retainedReply(submission: submission, conversation: conversation, recap: recap)
                guard !Task.isCancelled, replyWork[owner]?.hash == variant else { return }
                for client in interested {
                    guard client.followedTarget == target || workspaces.conversation(for: client.followedTarget ?? target) === conversation,
                          let channel = client.activeChannel else { continue }
                    client.followedTarget = target
                    send(.illustration(reply), over: channel, to: client)
                    client.publishedReplies.insert(reply.id)
                }
            } catch {
                guard !Task.isCancelled, replyWork[owner]?.hash == variant else { return }
                for client in interested {
                    guard client.followedTarget == target || workspaces.conversation(for: client.followedTarget ?? target) === conversation,
                          let channel = client.activeChannel else { continue }
                    send(.notice(Notice(text: "The visual recap is unavailable. Your task controls remain usable: \(error.localizedDescription)")), over: channel, to: client)
                }
            }
        }
        replyWork[owner] = (variant, task)
    }

    /// The open project's folder name; nil on the start screen.
    private static func workspaceName(_ conversation: ConversationManager) -> String? {
        let root = conversation.projectRoot
        return root.isEmpty ? nil : URL(fileURLWithPath: root).lastPathComponent
    }

    /// An attachment as data: an ACP embedded resource that Harn recognizes
    /// by media type and pairs with that type's reading brief.
    static func contentBlock(for attachment: Attachment, submissionID: String) -> HarnValue {
        .dict([
            "type": .string("resource"),
            "resource": .dict([
                "uri": .string("burin-attachment://\(submissionID)/\(attachment.mediaType)"),
                "mimeType": .string(attachment.mediaType),
                "text": .string(attachment.manifestJSON())
            ])
        ])
    }

    /// Lives in the admitted user payload, so reconnect reconciliation uses
    /// the same canonical record as replay rather than another receipt ledger.
    private static func describe(_ state: NWListener.State) -> String {
        switch state {
        case .ready: "Listening"
        case .setup: "Starting"
        case .waiting(let error): "Waiting: \(error.localizedDescription)"
        case .failed(let error): "Failed: \(error.localizedDescription)"
        case .cancelled: "Off"
        @unknown default: "Unknown"
        }
    }
}

/// Where one device connection is in the handshake from `CompanionHandshake`.
private enum CompanionClientPhase {
    case awaitingClientHello
    case awaitingSealedHello(SecureChannel, deviceID: String, pairing: Bool)
    case awaitingApproval(SecureChannel, deviceID: String, deviceName: String)
    /// The secret was issued; the pairing completes when the device confirms
    /// it kept it.
    case awaitingStoredConfirmation(SecureChannel, deviceID: String, deviceName: String, secret: Data)
    /// The device kept its secret; the Mac is recording it.
    case committingPairing
    case active(SecureChannel, deviceName: String)
}
