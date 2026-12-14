//
//  HarnCapabilities.swift
//  BurinCore
//
//  Harn `initialize` capability advertisements Burin gates features on.
//

import Foundation

private func agentCapabilities(_ capabilities: ACPValue?) -> [String: ACPValue]? {
    guard let root = capabilities?.objectValue else { return nil }
    return root["agentCapabilities"]?.objectValue
        ?? root["capabilities"]?.objectValue
        ?? root
}

public func harnCapabilitiesAdvertiseAgentEvents(_ capabilities: ACPValue?) -> Bool {
    guard let agentCapabilities = agentCapabilities(capabilities) else { return false }
    let methods = agentCapabilities["_meta"]?.objectValue?["harn"]?.objectValue?["extensionMethods"]?
        .arrayValue ?? []
    return methods.contains { value in
        (value.stringValue ?? value.objectValue?["method"]?.stringValue)
            == HarnProtocolConstants.harnAgentEventMethod
    }
}

/// When a user message sent with `session/prompt` `delivery` reaches the
/// session: `steer` joins the running turn at its next safe point, `queue`
/// opens a turn of its own after the running one ends.
public enum HarnPromptDelivery: String, Codable, CaseIterable, Sendable, Equatable {
    case steer
    case queue
}

/// The `agentCapabilities.promptCapabilities.delivery` advertisement. An
/// empty set means the agent takes no mid-turn user input, and the host
/// disables its steering affordances instead of sending a request the agent
/// cannot handle.
public struct HarnPromptDeliveryCapability: Sendable, Equatable {
    public let deliveries: Set<HarnPromptDelivery>

    public init(deliveries: Set<HarnPromptDelivery>) {
        self.deliveries = deliveries
    }

    public var isAdvertised: Bool { !deliveries.isEmpty }
    public var supportsSteer: Bool { deliveries.contains(.steer) }
    public var supportsQueue: Bool { deliveries.contains(.queue) }
}

/// Capability advertisement for Harn `session/remind` queue controls. Older
/// Harn releases accept reminder enqueueing but do not expose pending-list or
/// revoke controls, so Burin must gate those requests explicitly.
public struct HarnSessionReminderCapability: Sendable, Equatable {
    public let modes: Set<ReminderDeliveryMode>
    public let supportsPendingList: Bool
    public let supportsPendingRevoke: Bool

    public init(
        modes: Set<ReminderDeliveryMode>,
        supportsPendingList: Bool,
        supportsPendingRevoke: Bool
    ) {
        self.modes = modes
        self.supportsPendingList = supportsPendingList
        self.supportsPendingRevoke = supportsPendingRevoke
    }

    public var isAdvertised: Bool { !modes.isEmpty }
}

/// Parse `agentCapabilities.promptCapabilities.delivery` from an
/// `initialize` response. Absent or malformed reads as no delivery support.
public func harnCapabilitiesPromptDelivery(_ capabilities: ACPValue?) -> HarnPromptDeliveryCapability {
    let delivery = agentCapabilities(capabilities)?["promptCapabilities"]?.objectValue?["delivery"]?
        .objectValue ?? [:]
    return HarnPromptDeliveryCapability(deliveries: Set(delivery.keys.compactMap(HarnPromptDelivery.init(rawValue:))))
}

/// Parse the Harn `agentCapabilities.session.remind` advertisement. Returns
/// an empty capability for older Harn versions that only support enqueueing
/// `session/remind` and do not expose queue controls.
public func harnCapabilitiesSessionRemind(_ capabilities: ACPValue?) -> HarnSessionReminderCapability {
    let remind = agentCapabilities(capabilities)?["session"]?.objectValue?["remind"]?.objectValue ?? [:]
    let modes = Set((remind["modes"]?.arrayValue ?? []).compactMap { mode in
        mode.stringValue.flatMap(ReminderDeliveryMode.init(rawValue:))
    })
    let pending = remind["pending"]?.objectValue ?? [:]
    return HarnSessionReminderCapability(
        modes: modes,
        supportsPendingList: pending["list"]?.boolValue ?? false,
        supportsPendingRevoke: pending["revoke"]?.boolValue ?? false
    )
}
