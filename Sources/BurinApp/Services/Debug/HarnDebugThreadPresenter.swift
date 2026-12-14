//
//  HarnDebugThreadPresenter.swift
//  BurinApp
//
//  Presentation helpers for the optional Harn thread extensions carried
//  on DAP `Thread` rows. The generic debugger keeps owning DAP transport;
//  this layer only interprets Harn's parent/status/suspend fields for IDE
//  rendering.
//

import Foundation
import LSPClient

struct DebugThreadTreeNode: Identifiable, Equatable {
    var id: Int { thread.id }
    let thread: DAPThread
    let children: [DebugThreadTreeNode]
}

enum DebugControlKind {
    case continueExecution
    case pause
    case stepIn
    case stepOut
}

enum HarnDebugThreadPresenter {
    static func forest(from threads: [DAPThread]) -> [DebugThreadTreeNode] {
        let childrenByParent = Dictionary(grouping: threads.filter { $0.parentId != nil }) {
            $0.parentId ?? -1
        }
        let threadIds = Set(threads.map(\.id))
        let roots = threads.filter { thread in
            guard let parentId = thread.parentId else { return true }
            return !threadIds.contains(parentId)
        }

        func build(_ thread: DAPThread) -> DebugThreadTreeNode {
            let children = (childrenByParent[thread.id] ?? []).map(build)
            return DebugThreadTreeNode(thread: thread, children: children)
        }

        return roots.map(build)
    }

    static func isHarnLifecycleThread(_ thread: DAPThread?) -> Bool {
        guard let thread else { return false }
        return thread.parentId != nil
            || thread.status != nil
            || thread.suspendReason != nil
            || isDrainThread(thread)
    }

    static func isDrainThread(_ thread: DAPThread) -> Bool {
        thread.name.hasPrefix("drain[")
    }

    static func normalizedStatus(for thread: DAPThread) -> String? {
        thread.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func statusLabel(for thread: DAPThread) -> String? {
        guard let status = normalizedStatus(for: thread), !status.isEmpty else {
            return nil
        }
        switch status {
        case "completed":
            return String(localized: "DONE")
        case "cancelled":
            return String(localized: "CANCELLED")
        default:
            return status.uppercased()
        }
    }

    static func isSuspended(_ thread: DAPThread?) -> Bool {
        guard let thread else { return false }
        switch normalizedStatus(for: thread) {
        case "suspended", "paused", "waiting", "awaiting_input":
            return true
        default:
            return false
        }
    }

    static func iconName(for thread: DAPThread) -> String {
        if isDrainThread(thread) {
            return "arrow.triangle.branch"
        }
        if isHarnLifecycleThread(thread) {
            return "person.2"
        }
        return "circle"
    }

    static func detailText(for thread: DAPThread, eventDate: Date?, now: Date) -> String? {
        var parts: [String] = []
        if let reason = thread.suspendReason, !reason.isEmpty {
            parts.append(reason)
        }
        if isSuspended(thread), let eventDate {
            parts.append(ageText(since: eventDate, now: now))
        }
        return parts.isEmpty ? nil : parts.metadataJoined()
    }

    static func ageText(since date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 {
            return String(localized: "now")
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return String(localized: "\(minutes)m ago")
        }
        let hours = minutes / 60
        if hours < 24 {
            return String(localized: "\(hours)h ago")
        }
        let days = hours / 24
        return String(localized: "\(days)d ago")
    }

    static func controlHelp(
        for kind: DebugControlKind,
        selectedThread: DAPThread?,
        fallback: String
    ) -> String {
        guard isHarnLifecycleThread(selectedThread) else {
            return fallback
        }
        switch kind {
        case .continueExecution:
            return isSuspended(selectedThread) ? String(localized: "Resume with no input") : fallback
        case .pause:
            return String(localized: "Suspend this subagent")
        case .stepIn:
            return isSuspended(selectedThread) ? String(localized: "Resume one turn, then pause again") : fallback
        case .stepOut:
            return isSuspended(selectedThread) ? String(localized: "Cancel this subagent") : fallback
        }
    }

    static func stoppedStatusMessage(for event: DAPStoppedEvent) -> String {
        switch event.reason {
        case "suspend":
            return appendDetail(String(localized: "Paused on agent suspend"), detail: event.description)
        case "pause" where event.description == "awaiting input":
            return String(localized: "Paused for subagent input")
        default:
            return String(localized: "Paused on \(event.reason)")
        }
    }

    static func suspendedStatusMessage(for thread: DAPThread) -> String {
        appendDetail(String(localized: "Paused on agent suspend"), detail: thread.suspendReason)
    }

    private static func appendDetail(_ base: String, detail: String?) -> String {
        guard let detail, !detail.isEmpty else { return base }
        return "\(base): \(detail)"
    }
}
