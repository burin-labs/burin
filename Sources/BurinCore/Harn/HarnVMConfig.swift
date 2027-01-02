import Foundation

/// The complete launch contract, compared by the workspace runtime before reuse.
public struct HarnVMConfig: Sendable, Equatable {
    public enum TurnLifetime: Sendable, Equatable {
        case bounded
        case interactive
    }
    /// Explicit path to the harn binary. Takes precedence over PATH search.
    public var binaryPath: String?
    public var searchPATH: Bool
    /// Startup/request deadline, and the turn deadline in bounded mode.
    public var timeoutSeconds: TimeInterval
    /// Interactive turns end through Harn's lifecycle, budgets, or user controls.
    public var turnLifetime: TurnLifetime
    /// Arguments inserted before Harn subcommands for a stable launcher.
    public var launchArgumentsPrefix: [String]
    /// Provider credentials must already be projected to harn-secret references.
    public var extraEnvironment: [String: String]
    /// Environment authority snapshotted by Harn at session creation.
    public var sessionEnvironmentPolicy: HarnSessionEnvironmentPolicy
    /// Harn owns accumulation, enforcement, exhaustion events and live re-arm.
    public var spendingLimits: AgentSettings.SpendingLimits
    /// Host-resolved machine configuration, never a project pipeline input.
    public var privacyProfilePath: String
    /// Directories outside the workspace this run may also write. Granted only
    /// to a host-owned store's run (the memory pipeline's user-scope store),
    /// never to an agent session.
    public var extraWriteRoots: [String]
    /// Whether Harn snapshots the workspace before each prompt so Turn Rewind
    /// can restore it. The snapshot costs seconds on a large project, so only
    /// agent turns opt in; utility runs never rewind.
    public var tracksWorkspaceCheckpoints: Bool
    /// Whether the folder was trusted when the reply started, so that every part
    /// of it goes by the same answer. Nil asks when the process starts.
    public var folderIsTrusted: Bool?
    /// Set for a person's own chat: the language to ask in whether `gh` may use
    /// their GitHub login. Burin's program owns the question, answer and login.
    public var gitHubLoginLanguage: String?

    public init(
        binaryPath: String? = nil,
        searchPATH: Bool = true,
        timeoutSeconds: TimeInterval = 300,
        turnLifetime: TurnLifetime = .bounded,
        launchArgumentsPrefix: [String] = [],
        extraEnvironment: [String: String] = [:],
        sessionEnvironmentPolicy: HarnSessionEnvironmentPolicy = .inherited,
        spendingLimits: AgentSettings.SpendingLimits = .init(),
        privacyProfilePath: String = PrivacyProfile.configPath(),
        extraWriteRoots: [String] = [],
        tracksWorkspaceCheckpoints: Bool = false,
        folderIsTrusted: Bool? = nil,
        gitHubLoginLanguage: String? = nil
    ) {
        self.binaryPath = binaryPath
        self.searchPATH = searchPATH
        self.timeoutSeconds = timeoutSeconds
        self.turnLifetime = turnLifetime
        self.launchArgumentsPrefix = launchArgumentsPrefix
        self.extraEnvironment = extraEnvironment
        self.sessionEnvironmentPolicy = sessionEnvironmentPolicy
        self.spendingLimits = spendingLimits.normalized
        self.privacyProfilePath = privacyProfilePath
        self.extraWriteRoots = extraWriteRoots
        self.tracksWorkspaceCheckpoints = tracksWorkspaceCheckpoints
        self.folderIsTrusted = folderIsTrusted
        self.gitHubLoginLanguage = gitHubLoginLanguage
    }
}

/// Request to fork a live ACP session before receiving its first prompt.
public struct HarnSessionForkRequest: Sendable, Equatable {
    public let sourceSessionId: String
    public let selection: HarnSessionForkSelection
    public let branchName: String?

    public init(anchor: HarnHistoryAnchor, branchName: String? = nil) {
        self.init(sourceSessionId: anchor.sessionId, selection: .afterSourceEvent(anchor.sourceEventId), branchName: branchName)
    }

    public init(sourceSessionId: String, selection: HarnSessionForkSelection = .tip, branchName: String? = nil) {
        self.sourceSessionId = sourceSessionId
        self.selection = selection
        self.branchName = branchName
    }
}
