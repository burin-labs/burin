//
//  HarnWorkspaceAnchor.swift
//  BurinCore
//
//  Typed parser for Harn workspace-anchor payloads.
//

import Foundation

public struct HarnWorkspaceMountedRoot: Sendable, Equatable {
    public let path: String
    public let mountMode: String
    public let mountedAt: String?

    public init(path: String, mountMode: String = "extend", mountedAt: String? = nil) {
        self.path = path
        self.mountMode = mountMode
        self.mountedAt = mountedAt
    }

    init?(_ value: ACPValue?) {
        guard let object = value?.objectValue else { return nil }
        let path = object.stringField("path")
        guard !path.isEmpty else { return nil }
        self.path = path
        self.mountMode = object.stringField("mount_mode", "mountMode", default: "extend")
        self.mountedAt = object.optionalStringField("mounted_at", "mountedAt")
    }
}

public struct HarnWorkspaceAnchor: Sendable, Equatable {
    public let primary: String
    public let additionalRoots: [HarnWorkspaceMountedRoot]
    public let anchoredAt: String?

    public init(
        primary: String,
        additionalRoots: [HarnWorkspaceMountedRoot] = [],
        anchoredAt: String? = nil
    ) {
        self.primary = primary
        self.additionalRoots = additionalRoots
        self.anchoredAt = anchoredAt
    }

    init?(_ value: ACPValue?) {
        guard let object = value?.objectValue else { return nil }
        let primary = object.stringField("primary")
        guard !primary.isEmpty else { return nil }
        self.primary = primary
        self.additionalRoots = (object["additional_roots"]?.arrayValue ?? object["additionalRoots"]?.arrayValue ?? [])
            .compactMap(HarnWorkspaceMountedRoot.init)
        self.anchoredAt = object.optionalStringField("anchored_at", "anchoredAt")
    }
}

public struct HarnWorkspaceAnchorChange: Sendable, Equatable {
    public let sessionId: String
    public let previous: HarnWorkspaceAnchor?
    public let current: HarnWorkspaceAnchor
    public let carryTranscript: Bool
    public let compacted: Bool
    public let reason: String?

    public init(
        sessionId: String,
        previous: HarnWorkspaceAnchor?,
        current: HarnWorkspaceAnchor,
        carryTranscript: Bool = false,
        compacted: Bool = false,
        reason: String? = nil
    ) {
        self.sessionId = sessionId
        self.previous = previous
        self.current = current
        self.carryTranscript = carryTranscript
        self.compacted = compacted
        self.reason = reason
    }

    public init?(_ event: HarnAgentEventParams) {
        guard case .anchorChanged(let body) = event.payload,
              let current = HarnWorkspaceAnchor(body.current) else {
            return nil
        }
        self.sessionId = event.sessionId
        self.previous = HarnWorkspaceAnchor(body.previous)
        self.current = current
        self.carryTranscript = body.carryTranscript
        self.compacted = body.compacted
        self.reason = body.reason.trimmedNonEmpty
    }
}

private extension Dictionary where Key == String, Value == ACPValue {
    func stringField(_ keys: String..., default defaultValue: String = "") -> String {
        for key in keys {
            if let value = self[key]?.stringValue, !value.isEmpty {
                return value
            }
        }
        return defaultValue
    }

    func optionalStringField(_ keys: String...) -> String? {
        for key in keys {
            if let value = self[key]?.stringValue, !value.isEmpty {
                return value
            }
        }
        return nil
    }
}
