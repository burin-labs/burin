//
//  DrainDecisionControlIntent.swift
//  BurinApp
//

import Foundation

enum DrainDecisionControlKind: String, Equatable {
    case override
    case undo
}

struct DrainDecisionControlIntent: Equatable {
    let kind: DrainDecisionControlKind
    let pipelineId: String
    let itemId: String
    let itemSummary: String
    let originalAction: String
    let requestedAction: String?

    static let payloadKey = "burin.drainDecisionControlIntent"

    var asUserInfo: [AnyHashable: Any] {
        [Self.payloadKey: self]
    }

    static func from(userInfo: [AnyHashable: Any]?) -> DrainDecisionControlIntent? {
        userInfo?[payloadKey] as? DrainDecisionControlIntent
    }
}

extension Notification.Name {
    static let drainDecisionControlIntent = Notification.Name("burin.drainDecisionControlIntent")
}
