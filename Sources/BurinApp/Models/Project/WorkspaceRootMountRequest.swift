//
//  WorkspaceRootMountRequest.swift
//  BurinApp
//

import Foundation
import BurinCore

enum WorkspaceRootMountSource: Equatable {
    case command
    case scopeAlert(reminderID: String)
}

struct WorkspaceRootMountRequest: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let source: WorkspaceRootMountSource
    var mountMode: MountMode
}

enum WorkspaceReanchorSource: Equatable {
    case command
    case scopeAlert(reminderID: String)
}

struct WorkspaceReanchorRequest: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let source: WorkspaceReanchorSource
    var carryConversation: Bool = true
    var compactTranscript: Bool = false
}

/// Keys a scope alert attaches to `.addRootToWorkspace` / `.reanchorWorkspace`
/// so the editor shell skips the folder chooser and records the alert as the
/// request's source.
enum ScopeAlertNotificationKey {
    static let path = "scopeAlertPath"
    static let reminderID = "scopeAlertReminderID"
}

/// A scope alert's add-root or re-anchor request as the editor shell receives it.
struct ScopeAlertRequest {
    let path: String
    let reminderID: String
    /// The conversation whose panel showed the alert.
    let origin: AnyObject?
}

extension Notification.Name {
    /// The shell settled a scope alert's request; carries its reminder ID.
    static let scopeAlertResolved = Notification.Name("burin.scopeAlertResolved")
}

struct ScopeAlertReminderContext: Equatable {
    let reminderID: String
    let message: String
    let targetPath: String?
    let suggestedRootPath: String?

    var addRootLabel: String {
        guard let suggestedRootPath else { return "Add Root" }
        return "Add Root \(URL(fileURLWithPath: suggestedRootPath, isDirectory: true).lastPathComponent)"
    }

    var reanchorLabel: String {
        guard let suggestedRootPath else { return "Re-anchor here" }
        return "Re-anchor to \(URL(fileURLWithPath: suggestedRootPath, isDirectory: true).lastPathComponent)"
    }

    /// Ask the editor shell to add or re-anchor to this alert's folder. The
    /// originating conversation travels as the notification's object, so the
    /// shell acts only for the conversation whose workspace it owns.
    func post(_ name: Notification.Name, from conversation: AnyObject) {
        guard let suggestedRootPath else { return }
        NotificationCenter.default.post(name: name, object: conversation, userInfo: [
            ScopeAlertNotificationKey.path: suggestedRootPath,
            ScopeAlertNotificationKey.reminderID: reminderID
        ])
    }

    /// The folder and alert a notification carries, when a scope alert sent it.
    static func request(from notification: Notification) -> ScopeAlertRequest? {
        guard let path = notification.userInfo?[ScopeAlertNotificationKey.path] as? String,
              let reminderID = notification.userInfo?[ScopeAlertNotificationKey.reminderID] as? String
        else { return nil }
        return ScopeAlertRequest(path: path, reminderID: reminderID, origin: notification.object as AnyObject?)
    }

    /// Tell the originating panel its alert is settled, so it hides the bar.
    /// The conversation travels as the object; other panels ignore it.
    static func postResolved(reminderID: String, for conversation: AnyObject) {
        NotificationCenter.default.post(
            name: .scopeAlertResolved,
            object: conversation,
            userInfo: [ScopeAlertNotificationKey.reminderID: reminderID]
        )
    }

    /// The settled alert's ID, when the notification is for `conversation`.
    static func resolvedReminderID(from notification: Notification, for conversation: AnyObject) -> String? {
        guard (notification.object as AnyObject?) === conversation else { return nil }
        return notification.userInfo?[ScopeAlertNotificationKey.reminderID] as? String
    }

    init?(reminder: ReminderEntry, workspace: Workspace?) {
        guard Self.isScopeAlert(reminder) else { return nil }
        let cleaned = Self.cleanedMessage(reminder.body)
        reminderID = reminder.id
        message = cleaned.isEmpty ? reminder.body : cleaned
        targetPath = Self.firstAbsolutePath(in: message)
        suggestedRootPath = Self.suggestedRootPath(targetPath: targetPath, workspace: workspace)
    }

    /// A scope alert is the one reminder a person acts on: the IDE turns it
    /// into the add-root / re-anchor bar instead of agent-facing text.
    static func isScopeAlert(_ reminder: ReminderEntry) -> Bool {
        let normalizedTags = Set(reminder.tags.map { $0.replacingOccurrences(of: "-", with: "_").lowercased() })
        return normalizedTags.contains("scope_alert")
            || reminder.body.localizedCaseInsensitiveContains("<scope-alert")
    }

    private static func cleanedMessage(_ body: String) -> String {
        let withoutOpenTag = replace(pattern: #"<scope-alert[^>]*>"#, in: body, with: "")
        let withoutTags = replace(pattern: #"</scope-alert>"#, in: withoutOpenTag, with: "")
        let withoutOptions = replace(pattern: #"(?is)\n?\s*Three options:.*$"#, in: withoutTags, with: "")
        return withoutOptions
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replace(pattern: String, in text: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
    }

    private static func firstAbsolutePath(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"/[^\s'"<>),]+(?:/[^\s'"<>),]+)*"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let pathRange = Range(match.range, in: text) else {
            return nil
        }
        let path = String(text[pathRange])
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
        return (path as NSString).standardizingPath
    }

    private static func suggestedRootPath(targetPath: String?, workspace: Workspace?) -> String? {
        guard let targetPath, let workspace else { return nil }
        let normalizedTarget = (targetPath as NSString).standardizingPath
        let workspaceRoots = workspace.allRootPaths
        guard !workspaceRoots.contains(where: { root in
            CoreToolExecutor.pathIsContained(normalizedTarget, inRoot: root)
        }) else {
            return nil
        }

        let primaryParent = (workspace.primary.path as NSString).deletingLastPathComponent
        if CoreToolExecutor.pathIsContained(normalizedTarget, inRoot: primaryParent) {
            let suffix = String(normalizedTarget.dropFirst(primaryParent.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let first = suffix.split(separator: "/").first {
                let siblingRoot = (primaryParent as NSString).appendingPathComponent(String(first))
                if directoryExists(siblingRoot) {
                    return siblingRoot
                }
            }
        }

        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: normalizedTarget, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return normalizedTarget
        }
        var candidate = (normalizedTarget as NSString).deletingLastPathComponent
        while !candidate.isEmpty, candidate != "/" {
            if directoryExists(candidate),
               !containsPrimaryRoot(candidate: candidate, workspace: workspace) {
                return candidate
            }
            candidate = (candidate as NSString).deletingLastPathComponent
        }
        return nil
    }

    private static func containsPrimaryRoot(candidate: String, workspace: Workspace) -> Bool {
        let candidatePath = (candidate as NSString).standardizingPath
        let primaryPath = (workspace.primary.path as NSString).standardizingPath
        if primaryPath == candidatePath || primaryPath.hasPrefix(candidatePath + "/") {
            return true
        }
        let resolvedCandidate = URL(fileURLWithPath: candidatePath).resolvingSymlinksInPath().path
        let resolvedPrimary = URL(fileURLWithPath: primaryPath).resolvingSymlinksInPath().path
        return resolvedPrimary == resolvedCandidate
            || resolvedPrimary.hasPrefix(resolvedCandidate + "/")
    }

    private static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}
