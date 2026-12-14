import Foundation

public enum DashboardWidgetLifecycleState: String, Codable, Sendable, Equatable {
    case unloaded
    case snapshot
    case loading
    case active
    case suspended
    case failed
}

public protocol DashboardWidgetHostBridge: Sendable {
    func handle(
        request: DashboardWidgetBridgeRequest,
        action: DashboardWidgetHostAction,
        manifest: DashboardWidgetManifest
    ) async -> Result<JSONValue?, DashboardWidgetBridgeError>
}

public actor DashboardWidgetSession {
    public let manifest: DashboardWidgetManifest
    public private(set) var state: DashboardWidgetLifecycleState
    public private(set) var blockedEvents: [DashboardWidgetBridgeBlocked]
    public private(set) var lastFailure: DashboardWidgetBridgeError?

    private let bridge: DashboardWidgetHostBridge
    private let actionsByName: [String: DashboardWidgetHostAction]

    public init(manifest: DashboardWidgetManifest, bridge: DashboardWidgetHostBridge) {
        self.manifest = manifest
        self.bridge = bridge
        self.state = .unloaded
        self.blockedEvents = []
        self.lastFailure = nil
        self.actionsByName = Dictionary(
            uniqueKeysWithValues: manifest.hostActions.map { ($0.name, $0) }
        )
    }

    public func transition(to newState: DashboardWidgetLifecycleState) {
        state = newState
    }

    public func recordBlocked(_ event: DashboardWidgetBridgeBlocked) {
        blockedEvents.append(event)
        if case .malformedEnvelope = event {
            lastFailure = DashboardWidgetBridgeError(
                code: "malformed_envelope",
                message: event.summary
            )
        }
    }

    public func clearBlockedEvents() {
        blockedEvents.removeAll()
    }

    public enum DecodeOutcome: Equatable, Sendable {
        case ok(DashboardWidgetBridgeRequest)
        case blocked(DashboardWidgetBridgeBlocked)
    }

    public func decode(envelope data: Data) -> DecodeOutcome {
        do {
            let request = try JSONDecoder().decode(DashboardWidgetBridgeRequest.self, from: data)
            return .ok(request)
        } catch {
            return .blocked(.malformedEnvelope(String(describing: error)))
        }
    }

    public func dispatch(_ request: DashboardWidgetBridgeRequest) async -> DashboardWidgetBridgeResponse {
        if !manifest.capabilities.contains(.hostBridge) {
            recordBlocked(.missingCapability(.hostBridge))
            return DashboardWidgetBridgeResponse.failure(
                id: request.id,
                error: DashboardWidgetBridgeError(
                    code: "missing_capability",
                    message: "Widget did not declare the host_bridge capability."
                )
            )
        }
        guard let action = actionsByName[request.action] else {
            recordBlocked(.unknownAction(request.action))
            return DashboardWidgetBridgeResponse.failure(
                id: request.id,
                error: DashboardWidgetBridgeError(
                    code: "unknown_action",
                    message: "Widget tried to invoke undeclared host action '\(request.action)'."
                )
            )
        }
        let result = await bridge.handle(request: request, action: action, manifest: manifest)
        switch result {
        case .success(let value):
            return DashboardWidgetBridgeResponse.success(id: request.id, result: value)
        case .failure(let error):
            lastFailure = error
            return DashboardWidgetBridgeResponse.failure(id: request.id, error: error)
        }
    }
}
