//
//  DashboardWidgetHostBridges.swift
//  burin
//

import Foundation
import BurinCore

/// Reference implementation. Echoes a payload back and records notify
/// requests so the IDE can surface them as toasts. Real host actions
/// (dashboard mutations, agent dispatch, connector reads) are added later. The bridge protocol here is intentionally permissive so
/// callers can supply their own implementation per widget.
struct EchoDashboardWidgetHostBridge: DashboardWidgetHostBridge {
    let onNotify: @Sendable (String, BurinCore.JSONValue?) -> Void

    init(onNotify: @escaping @Sendable (String, BurinCore.JSONValue?) -> Void = { _, _ in }) {
        self.onNotify = onNotify
    }

    func handle(
        request: DashboardWidgetBridgeRequest,
        action: DashboardWidgetHostAction,
        manifest _: DashboardWidgetManifest
    ) async -> Result<BurinCore.JSONValue?, DashboardWidgetBridgeError> {
        switch action.name {
        case DashboardWidgetActionNames.echo:
            return .success(request.payload)
        case DashboardWidgetActionNames.notify:
            let text: String
            if case .object(let object) = request.payload, case .string(let value) = object["text"] {
                text = value
            } else if case .string(let value) = request.payload {
                text = value
            } else {
                return .failure(DashboardWidgetBridgeError(
                    code: "invalid_payload",
                    message: "host.notify requires a 'text' string."
                ))
            }
            onNotify(text, request.payload)
            return .success(.object(["ok": .bool(true)]))
        default:
            return .failure(DashboardWidgetBridgeError(
                code: "unhandled_action",
                message: "Bridge has no handler for '\(action.name)'."
            ))
        }
    }
}
