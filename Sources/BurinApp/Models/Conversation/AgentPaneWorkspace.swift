//
//  AgentPaneWorkspace.swift
//  burin
//
//  State model for the tiled multi-agent workspace.
//

import Foundation

enum AgentPaneFocusUserInfoKey {
    static let paneID = "paneID"
}

enum AgentPaneLayoutPreset: String, CaseIterable, Codable, Identifiable {
    case single = "single"
    case twoByOne = "2x1"
    case twoByTwo = "2x2"
    case threeByOne = "3x1"

    var id: String { rawValue }

    var paneCount: Int {
        switch self {
        case .single: return 1
        case .twoByOne: return 2
        case .twoByTwo: return 4
        case .threeByOne: return 3
        }
    }

    var displayName: String {
        switch self {
        case .single: return "1"
        case .twoByOne: return String(localized: "2x1")
        case .twoByTwo: return String(localized: "2x2")
        case .threeByOne: return String(localized: "3x1")
        }
    }

    var systemImage: String {
        switch self {
        case .single: return "rectangle"
        case .twoByOne: return "rectangle.split.1x2"
        case .twoByTwo: return "square.grid.2x2"
        case .threeByOne: return "rectangle.split.3x1"
        }
    }

    static func fitting(paneCount: Int) -> AgentPaneLayoutPreset {
        allCases
            .filter { $0.paneCount >= paneCount }
            .min { $0.paneCount < $1.paneCount } ?? .twoByTwo
    }
}

enum AgentPaneIsolationTier: String, CaseIterable, Codable, Identifiable {
    case sharedWorkspace = "shared_workspace"
    case worktreePerPane = "worktree_per_pane"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .sharedWorkspace: return String(localized: "Shared workspace")
        case .worktreePerPane: return String(localized: "Worktree per pane")
        }
    }

    var shortName: String {
        switch self {
        case .sharedWorkspace: return "Shared"
        case .worktreePerPane: return "Worktree"
        }
    }

    var systemImage: String {
        switch self {
        case .sharedWorkspace: return "folder"
        case .worktreePerPane: return "arrow.triangle.branch"
        }
    }

    var usesIndependentWorkspace: Bool {
        self != .sharedWorkspace
    }
}

struct AgentPaneUsageSummary: Equatable {
    let paneCount: Int
    let runningPaneCount: Int
    let tokenCount: Int
    let costUSD: Double

    var hasUsage: Bool {
        tokenCount > 0 || costUSD > 0
    }
}

@MainActor
final class AgentPaneSession: ObservableObject, Identifiable {
    let id: UUID
    let isPrimary: Bool
    let forkEventIndex: Int?
    let conversation: ConversationManager
    @Published var title: String

    init(
        id: UUID = UUID(),
        title: String,
        isPrimary: Bool = false,
        forkEventIndex: Int? = nil,
        conversation: ConversationManager
    ) {
        self.id = id
        self.title = title
        self.isPrimary = isPrimary
        self.forkEventIndex = forkEventIndex
        self.conversation = conversation
    }
}

@MainActor
final class AgentPaneWorkspace: ObservableObject {
    private enum DefaultsKey {
        static let layoutPreset = "burin_agentPaneLayoutPreset"
        static let isolationTier = "burin_agentPaneIsolationTier"
    }

    private let defaults: UserDefaults
    private let primaryPane: AgentPaneSession

    @Published private(set) var panes: [AgentPaneSession]
    @Published var focusedPaneID: UUID
    @Published var layoutPreset: AgentPaneLayoutPreset {
        didSet { defaults.set(layoutPreset.rawValue, forKey: DefaultsKey.layoutPreset) }
    }
    @Published var isolationTier: AgentPaneIsolationTier {
        didSet {
            defaults.set(isolationTier.rawValue, forKey: DefaultsKey.isolationTier)
            primaryPane.conversation.worktreePerPane = isolationTier.usesIndependentWorkspace
        }
    }

    init(primaryConversation: ConversationManager, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.primaryPane = AgentPaneSession(
            title: "Agent 1",
            isPrimary: true,
            conversation: primaryConversation
        )
        self.panes = [primaryPane]
        self.focusedPaneID = primaryPane.id

        if let saved = defaults.string(forKey: DefaultsKey.layoutPreset),
           let preset = AgentPaneLayoutPreset(rawValue: saved) {
            self.layoutPreset = preset
        } else {
            self.layoutPreset = .single
        }

        if let saved = defaults.string(forKey: DefaultsKey.isolationTier),
           let tier = AgentPaneIsolationTier(rawValue: saved) {
            self.isolationTier = tier
        } else {
            self.isolationTier = primaryConversation.worktreePerPane ? .worktreePerPane : .sharedWorkspace
        }
        primaryConversation.worktreePerPane = isolationTier.usesIndependentWorkspace
    }

    var visiblePanes: [AgentPaneSession] {
        Array(panes.prefix(layoutPreset.paneCount))
    }

    var focusedPaneIndex: Int? {
        visiblePanes.firstIndex { $0.id == focusedPaneID }
    }

    func applyLayoutPreset(
        _ preset: AgentPaneLayoutPreset,
        makePane: (Int) -> AgentPaneSession
    ) {
        layoutPreset = preset
        ensurePaneCount(preset.paneCount, makePane: makePane)
        if !visiblePanes.contains(where: { $0.id == focusedPaneID }) {
            focusedPaneID = visiblePanes.first?.id ?? primaryPane.id
        }
    }

    func appendPane(_ pane: AgentPaneSession) {
        guard panes.count < AgentPaneLayoutPreset.twoByTwo.paneCount else { return }
        panes.append(pane)
        focusedPaneID = pane.id
        if panes.count > layoutPreset.paneCount {
            layoutPreset = .fitting(paneCount: panes.count)
        }
    }

    func closePane(_ id: UUID) {
        guard let pane = panes.first(where: { $0.id == id }), !pane.isPrimary else { return }
        pane.conversation.cancelCurrentOperation()
        pane.conversation.sessionInputs.reset()
        panes.removeAll { $0.id == id }
        if layoutPreset.paneCount > panes.count {
            layoutPreset = AgentPaneLayoutPreset.allCases
                .last(where: { $0.paneCount <= panes.count }) ?? .single
        }
        if focusedPaneID == id {
            focusedPaneID = visiblePanes.last?.id ?? primaryPane.id
        }
    }

    func focusPane(_ id: UUID) {
        guard visiblePanes.contains(where: { $0.id == id }) else { return }
        focusedPaneID = id
    }

    @discardableResult
    func focusPane(at index: Int) -> AgentPaneSession? {
        guard index >= 0, index < visiblePanes.count else { return nil }
        let pane = visiblePanes[index]
        focusedPaneID = pane.id
        return pane
    }

    @discardableResult
    func focusNextPane() -> AgentPaneSession? {
        let panes = visiblePanes
        guard !panes.isEmpty else { return nil }
        let currentIndex = panes.firstIndex { $0.id == focusedPaneID } ?? 0
        let nextIndex = panes.index(after: currentIndex) % panes.count
        focusedPaneID = panes[nextIndex].id
        return panes[nextIndex]
    }

    @discardableResult
    func focusPreviousPane() -> AgentPaneSession? {
        let panes = visiblePanes
        guard !panes.isEmpty else { return nil }
        let currentIndex = panes.firstIndex { $0.id == focusedPaneID } ?? 0
        let nextIndex = currentIndex == 0 ? panes.count - 1 : currentIndex - 1
        focusedPaneID = panes[nextIndex].id
        return panes[nextIndex]
    }

    func cancelAllRunningPanes() {
        panes.filter(\.conversation.isProcessing).forEach { $0.conversation.cancelCurrentOperation() }
    }

    func usageSummary(costUSD: Double) -> AgentPaneUsageSummary {
        AgentPaneUsageSummary(
            paneCount: visiblePanes.count,
            runningPaneCount: visiblePanes.filter(\.conversation.isProcessing).count,
            tokenCount: visiblePanes.reduce(0) { $0 + $1.conversation.runtimeState.estimatedTokensUsed },
            costUSD: costUSD
        )
    }

    private func ensurePaneCount(
        _ targetCount: Int,
        makePane: (Int) -> AgentPaneSession
    ) {
        while panes.count < targetCount {
            panes.append(makePane(panes.count + 1))
        }
        while panes.count > targetCount, let removable = panes.last, !removable.isPrimary {
            removable.conversation.cancelCurrentOperation()
            removable.conversation.sessionInputs.reset()
            panes.removeLast()
        }
    }
}
