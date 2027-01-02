import BurinCompanionKit
import BurinCore
import BurinHostCoreBindings
import Foundation

/// The projects open in this IDE that a companion device can follow, and
/// each one's atlas as the atlas pipeline last wrote it.
@MainActor
final class CompanionWorkspaces {
    private struct Weak {
        weak var conversation: ConversationManager?
    }

    private var known: [Weak] = []
    private var retained: [CompanionTarget: ConversationManager] = [:]

    /// Every editor window that shows itself registers its conversation.
    func register(_ conversation: ConversationManager) {
        if conversation.companionStoreRoot == nil, !conversation.projectRoot.isEmpty {
            conversation.companionStoreRoot = HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: conversation.projectRoot)).projectRoot.path
        }
        known.removeAll { $0.conversation == nil || $0.conversation === conversation }
        known.append(Weak(conversation: conversation))
    }

    /// Open projects, one row per folder, most recently shown last.
    func projectList(selected: ConversationManager?) -> ProjectList {
        var seen = Set<String>()
        let projects: [ProjectSummary] = known.reversed().compactMap { entry in
            guard let conversation = entry.conversation, !conversation.companionTarget.projectID.isEmpty,
                  seen.insert(conversation.companionTarget.projectID).inserted else { return nil }
            return ProjectSummary(
                id: conversation.companionTarget.projectID,
                name: URL(fileURLWithPath: conversation.projectRoot).lastPathComponent,
                isBusy: conversation.isProcessing
            )
        }.reversed()
        let selectedRoot = selected?.companionTarget.projectID
        return ProjectList(projects: projects, selectedID: selectedRoot?.isEmpty == false ? selectedRoot : nil)
    }

    /// The window showing `projectID`, most recently shown first.
    func conversation(forProject projectID: String) -> ConversationManager? {
        known.reversed().lazy.compactMap(\.conversation).first { $0.companionTarget.projectID == projectID }
    }

    func conversation(for target: CompanionTarget) -> ConversationManager? {
        known.reversed().lazy.compactMap(\.conversation).first { conversation in
            conversation.representsCompanionTarget(target)
        }
    }

    func sessionList(selected: ConversationManager?) -> CompanionSessionList {
        CompanionSessionList(sessions: known.compactMap { entry in
            guard let conversation = entry.conversation, !conversation.projectRoot.isEmpty else { return nil }
            return CompanionSessionSummary(
                target: conversation.companionTarget,
                title: conversation.entries.first(where: { $0.kind == .userMessage })?.text ?? "New task",
                isRunning: conversation.isProcessing || conversation.admittingTurn
            )
        }, selected: selected?.companionTarget)
    }

    /// Starts through the existing native conversation and Harn runtime.
    func newConversation(projectID: String) -> ConversationManager? {
        guard let source = conversation(forProject: projectID) else { return nil }
        let manager = ConversationManager(defaults: source.userDefaults, workspaceSideEffectsEnabled: false)
        manager.configure(apiKey: "", projectRoot: projectID)
        manager.usesChatHistorySessionGoal = false
        manager.userRules = source.userRules
        manager.chatMode = source.chatMode
        retained[manager.companionTarget] = manager
        register(manager)
        return manager
    }

    func loadConversation(for target: CompanionTarget) async throws -> ConversationManager? {
        if let existing = conversation(for: target) { return existing }
        guard case .session(let id) = target.conversation,
              conversation(forProject: target.projectID) != nil else { return nil }
        let root = target.projectID
        let stored = try await Task.detached {
            try HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: root)).listSessions()
        }.value
        guard stored.contains(where: { $0.id == id }) else { return nil }
        ProjectServices.existing(at: root)?.chatHistory.cleanUp?.openedSessions.insert(id)
        let client = try await Self.canonicalClient(projectRoot: root)
        let timeline = try await client.fetchCanonicalSessionTimeline(sessionID: id)
        let history = try? await client.fetchCanonicalHistoryBoundaries(sessionID: id)
        guard let manager = newConversation(projectID: root) else { return nil }
        let entries = manager.chatHistory.restoreEntries(from: manager.chatHistory.savedMessages(from: timeline.nodes, history: history))
        manager.entries = entries
        manager.restoreCanonicalTranscript(entries, sessionID: id)
        manager.rebuildMessageHistory()
        manager.updateContextUsage()
        return manager
    }

    /// The project's session server, started when it is not running. It only
    /// reads and edits stored sessions, so it always runs the bundled pipeline:
    /// opening a chat must not run code the project ships, trusted or not.
    static func canonicalClient(projectRoot: String) async throws -> LocalAgentServerClient {
        let profile = try PrivacyProfile.loadValidated()
        guard let binary = HarnVMBridge.findHarnBinary(config: HarnVMConfig()),
              let pipeline = HarnVMBridge.resolvePipeline(
                  named: "mode/auto", projectRoot: projectRoot, workspaceTrust: .untrusted
              ) else {
            throw LocalAgentServerError.transport("The saved-session runtime is unavailable.")
        }
        await ProjectServices.existing(at: projectRoot)?.chatHistory.cleanUp?.makeWay()
        return try await ProjectSessionServer.shared.client(for: .init(
            projectRoot: serverRoot(projectRoot), pipelinePath: pipeline, harnBinaryPath: binary, privacyProfile: profile
        ))
    }

    static func stopServer(projectRoot: String) async {
        await ProjectSessionServer.shared.stop(projectRoot: serverRoot(projectRoot))
    }

    /// One spelling per folder, however it was opened.
    private static func serverRoot(_ projectRoot: String) -> String {
        HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: projectRoot)).projectRoot.path
    }

    /// Answers an atlas request: the cached atlas at once when there is one and
    /// no rebuild was asked for, else a `building` snapshot; then the atlas the
    /// pipeline confirms, sent only when it differs from what was already sent.
    static func serveAtlas(
        projectRoot: String,
        refresh: Bool,
        send: @escaping @MainActor (AtlasSnapshot) -> Void
    ) async {
        let cached = await atlasSnapshot(projectRoot: projectRoot)
        let first = !refresh && cached.state == .ready
            ? cached
            : AtlasSnapshot(projectID: projectRoot, state: .building, detail: "Building the atlas on your Mac.")
        send(first)
        let current: AtlasSnapshot
        do {
            let data = try await ArchitectureAtlasService.shared.atlas(projectRoot: projectRoot, force: refresh)
            current = AtlasSnapshot(projectID: projectRoot, state: .ready, atlas: try Atlas.decode(data))
        } catch {
            current = AtlasSnapshot(projectID: projectRoot, state: .unavailable, detail: error.localizedDescription)
        }
        if current != first {
            send(current)
        }
    }

    /// Reads the project's cached atlas off the main actor.
    static func atlasSnapshot(projectRoot: String) async -> AtlasSnapshot {
        let url = URL(fileURLWithPath: projectRoot).appendingPathComponent(".burin/architecture/atlas.json")
        return await Task.detached {
            // Throws away an overview that was saved under older path rules.
            _ = prepareDefaultHarnStateDirectory(projectRoot: projectRoot)
            guard let data = try? Data(contentsOf: url) else {
                return AtlasSnapshot(projectID: projectRoot, state: .unavailable, detail: "This project has no atlas yet.")
            }
            do {
                return AtlasSnapshot(projectID: projectRoot, state: .ready, atlas: try Atlas.decode(data))
            } catch {
                return AtlasSnapshot(projectID: projectRoot, state: .unavailable, detail: "This project's atlas is from a different Burin version. Rebuild it on your Mac.")
            }
        }.value
    }
}

extension ConversationManager {
    func representsCompanionTarget(_ target: CompanionTarget) -> Bool {
        guard companionTarget.projectID == target.projectID else { return false }
        switch target.conversation {
        case .draft(let id): return draftConversationID == id
        case .session(let id): return representedSessionID == id
        }
    }

    var companionTarget: CompanionTarget {
        CompanionTarget(projectID: companionStoreRoot ?? projectRoot, conversation: representedSessionID.map {
            .session($0)
        } ?? .draft(draftConversationID))
    }
}
