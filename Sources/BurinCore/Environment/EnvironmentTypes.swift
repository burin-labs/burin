//
//  EnvironmentTypes.swift
//  BurinCore
//
//  Shared types for the environment scanner: tool categories, statuses,
//  detected-tool records, and the per-OS install command struct.
//

import Foundation

public enum ToolCategory: String, CaseIterable, Codable, Sendable {
    case packageManager
    case runtime
    case buildTool
    case versionManager
    case container
    case infrastructure
    case vcs
    case languageServer
    case linter

    public var displayName: String {
        switch self {
        case .packageManager: return "Package managers"
        case .runtime: return "Languages & runtimes"
        case .buildTool: return "Build tools"
        case .versionManager: return "Version managers"
        case .container: return "Containers & orchestration"
        case .infrastructure: return "Infrastructure & DevOps"
        case .vcs: return "Version control"
        case .languageServer: return "Language servers"
        case .linter: return "Linters & formatters"
        }
    }
}

public enum ToolStatus: Codable, Equatable, Sendable {
    case found(version: String, path: String)
    case notFound
    /// The check never ran to an answer: it timed out, or the scan's overall
    /// time budget cut it. Distinct from `notFound` on purpose. Reporting it
    /// as not installed tells a person to install something they may already
    /// have, on the strength of a check that measured nothing (bc#8991).
    case neverAnswered(reason: String)
    case versionMismatch(found: String, required: String)
}

/// Install commands keyed by platform. Callers pick one at runtime via
/// `command(for:)`. Pass the package/binary name, not a shell expression,
/// when possible — the scanner does not re-escape.
public struct PlatformInstallCommands: Sendable, Codable, Equatable {
    public var macOS: String?
    public var linuxApt: String?
    public var linuxPacman: String?
    public var windowsWinget: String?
    /// Runtime-managed fallback (e.g. `pipx install foo`, `npm i -g foo`,
    /// `go install ...@latest`). Used when no OS-specific command is set.
    public var generic: String?

    public init(
        macOS: String? = nil,
        linuxApt: String? = nil,
        linuxPacman: String? = nil,
        windowsWinget: String? = nil,
        generic: String? = nil
    ) {
        self.macOS = macOS
        self.linuxApt = linuxApt
        self.linuxPacman = linuxPacman
        self.windowsWinget = windowsWinget
        self.generic = generic
    }

    public func command(for host: HostOS) -> String? {
        switch host {
        case .macOS: return macOS ?? generic
        case .linuxApt: return linuxApt ?? generic
        case .linuxPacman: return linuxPacman ?? linuxApt ?? generic
        case .linuxOther: return generic ?? linuxApt
        case .windows: return windowsWinget ?? generic
        case .unknown: return generic
        }
    }

    /// True when at least one platform has a command available.
    public var hasAnyCommand: Bool {
        macOS != nil || linuxApt != nil || linuxPacman != nil
            || windowsWinget != nil || generic != nil
    }

    // MARK: Convenience builders
    public static func brewOnly(_ formula: String) -> Self {
        .init(macOS: "brew install \(formula)")
    }

    public static func brewAndApt(brew: String, apt: String) -> Self {
        .init(macOS: "brew install \(brew)", linuxApt: "sudo apt install -y \(apt)")
    }

    public static func systemPkg(brew: String, apt: String, pacman: String? = nil) -> Self {
        .init(
            macOS: "brew install \(brew)",
            linuxApt: "sudo apt install -y \(apt)",
            linuxPacman: pacman.map { "sudo pacman -S --noconfirm \($0)" }
        )
    }
}

public struct DetectedTool: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let category: ToolCategory
    public let status: ToolStatus
    public let installHint: String?
    /// Resolved install command for the current host, if any. Mirrors the
    /// legacy `String?` shape so existing callers keep working.
    public let installCommand: String?
    public let installCommands: PlatformInstallCommands
    public let docsURL: String?

    public init(
        id: String,
        displayName: String,
        category: ToolCategory,
        status: ToolStatus,
        installHint: String?,
        installCommand: String?,
        installCommands: PlatformInstallCommands,
        docsURL: String?
    ) {
        self.id = id
        self.displayName = displayName
        self.category = category
        self.status = status
        self.installHint = installHint
        self.installCommand = installCommand
        self.installCommands = installCommands
        self.docsURL = docsURL
    }
}

public struct ToolDefinition: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let category: ToolCategory
    public let checkCommand: String
    public let versionRegex: String
    public let installHint: String?
    public let installCommands: PlatformInstallCommands
    public let docsURL: String?
    /// Binary name for `which`/`where` lookups; defaults to the tool id.
    public let binaryName: String?

    public init(
        id: String,
        displayName: String,
        category: ToolCategory,
        checkCommand: String,
        versionRegex: String,
        installHint: String?,
        installCommands: PlatformInstallCommands,
        docsURL: String?,
        binaryName: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.category = category
        self.checkCommand = checkCommand
        self.versionRegex = versionRegex
        self.installHint = installHint
        self.installCommands = installCommands
        self.docsURL = docsURL
        self.binaryName = binaryName
    }
}
