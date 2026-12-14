//
//  SubagentLifecycleControlIntent.swift
//  burin
//

import BurinCore
import Foundation

enum SubagentLifecycleControlKind: String, Equatable {
    case resume
    case cancel
    case forget
    /// Resume a stale subagent whose runtime process is gone but whose
    /// persisted snapshot survives. Wraps Harn's
    /// `__host_worker_resume(snapshot_path, ...)` overload.
    case resumeFromSnapshot
}

struct SubagentLifecycleControlIntent: Equatable {
    let kind: SubagentLifecycleControlKind
    let handle: String
    let input: ACPValue?
    let continueTranscript: Bool
    /// Populated only when `kind == .resumeFromSnapshot`; the bridge
    /// passes this in place of `handle` as the resume target.
    let snapshotRef: String?

    init(
        kind: SubagentLifecycleControlKind,
        handle: String,
        input: ACPValue? = nil,
        continueTranscript: Bool = true,
        snapshotRef: String? = nil
    ) {
        self.kind = kind
        self.handle = handle
        self.input = input
        self.continueTranscript = continueTranscript
        self.snapshotRef = snapshotRef
    }

    static let payloadKey = "burin.subagentLifecycleControlIntent"

    var asUserInfo: [AnyHashable: Any] {
        [Self.payloadKey: self]
    }

    static func from(userInfo: [AnyHashable: Any]?) -> SubagentLifecycleControlIntent? {
        userInfo?[payloadKey] as? SubagentLifecycleControlIntent
    }
}

struct SubagentTranscriptOpenIntent {
    let handle: String
    let sessionId: String?
    let snapshotRef: String?

    static let payloadKey = "burin.subagentTranscriptOpenIntent"

    var asUserInfo: [AnyHashable: Any] {
        [Self.payloadKey: self]
    }

    static func from(userInfo: [AnyHashable: Any]?) -> SubagentTranscriptOpenIntent? {
        userInfo?[payloadKey] as? SubagentTranscriptOpenIntent
    }
}

extension Notification.Name {
    static let subagentLifecycleControlIntent = Notification.Name("burin.subagentLifecycleControlIntent")
    static let openSubagentTranscript = Notification.Name("burin.openSubagentTranscript")
}
