//
//  ApprovalModeManager.swift
//  burin
//
//  Four-tier approval system for agent tool execution:
//  - Suggest: ask permission for every tool call
//  - Auto Edit: read and edit this project freely, ask before commands,
//    network access, deletes, moves, and desktop control
//  - Auto-Review: Auto Edit's rules, with a reviewer model answering first and
//    asking you about anything it will not approve (the default)
//  - Full Auto: everything runs automatically
//
//  The tiers are this surface's names for `PermissionApprovalMode`, which the
//  TUI shares. Which one a fresh install starts in is owned once, by
//  `PermissionApprovalMode.interactiveDefault`.
//

import Foundation
import BurinCore

/// Controls when the agent asks for user approval before executing tools
enum ApprovalMode: String, CaseIterable {
    /// The tier a fresh install starts in.
    ///
    /// Held to `PermissionApprovalMode.interactiveDefault` — the one owner of
    /// the answer, shared with the TUI — by
    /// `ApprovalModeTests.testDefaultModeIsTheSharedInteractiveDefault`. Stated
    /// as a literal rather than searched for at runtime so a mapping that lost
    /// this tier fails the test loudly instead of falling back to a stricter
    /// tier that nobody chose.
    static let defaultMode: ApprovalMode = .autoReview

    /// Ask permission for every tool call
    case suggest = "suggest"
    /// Auto-approve reads/writes/edits inside this project; ask for commands,
    /// network access, deletes, moves, and desktop control
    case autoEdit = "auto_edit"
    /// Auto Edit's rule set, with a reviewer model answering each ask first.
    /// Whatever it declines still comes to you.
    case autoReview = "auto_review"
    /// Everything runs automatically — full autonomous mode
    case fullAuto = "full_auto"

    var displayName: String {
        switch self {
        case .suggest: return String(localized: "Suggest")
        case .autoEdit: return String(localized: "Auto Edit")
        case .autoReview: return String(localized: "Auto-Review")
        case .fullAuto: return String(localized: "Full Auto")
        }
    }

    var description: String {
        switch self {
        case .suggest:
            return String(localized: "Asks permission for every tool call. Safest mode — you approve each file read, edit, and command.")
        case .autoEdit:
            return String(localized: "Reads and edits in this project go ahead on their own. Running commands, reaching the network, deleting, moving, and controlling your desktop ask you every time. A project you have not trusted stays read-only.")
        case .autoReview:
            return String(localized: "The default. Reads and edits in this project go ahead on their own. A reviewer model approves routine commands and asks you about anything it will not approve. A project you have not trusted stays read-only.")
        case .fullAuto:
            return String(localized: "Runs everything automatically. No confirmations. Fastest mode — trust the agent fully.")
        }
    }

    var permissionApprovalMode: PermissionApprovalMode {
        switch self {
        case .suggest:
            return .prompt
        case .autoEdit, .autoReview:
            return .autoEdit
        case .fullAuto:
            return .auto
        }
    }

    /// Who answers the asks `permissionApprovalMode` produces.
    var approvalResolver: PermissionApprovalResolver {
        switch self {
        case .autoReview:
            return .autoReview
        case .suggest, .autoEdit, .fullAuto:
            return .host
        }
    }

    /// Current mode from UserDefaults
    static var current: ApprovalMode {
        persisted(UserDefaults.standard.string(forKey: "burin_approvalMode"))
    }

    static func persisted(_ rawValue: String?) -> ApprovalMode {
        rawValue.flatMap(ApprovalMode.init(rawValue:)) ?? defaultMode
    }
}
