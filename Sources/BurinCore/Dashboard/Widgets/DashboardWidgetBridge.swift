import Foundation

public struct DashboardWidgetBridgeRequest: Codable, Equatable, Sendable {
    public static let envelopeVersion = 1

    public let id: String
    public let action: String
    public let payload: JSONValue?
    public let envelopeVersion: Int

    public init(
        id: String,
        action: String,
        payload: JSONValue? = nil,
        envelopeVersion: Int = DashboardWidgetBridgeRequest.envelopeVersion
    ) {
        self.id = id
        self.action = action
        self.payload = payload
        self.envelopeVersion = envelopeVersion
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case id, action, payload, envelopeVersion }
}

public struct DashboardWidgetBridgeError: Codable, Equatable, Sendable, Error {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public struct DashboardWidgetBridgeResponse: Codable, Equatable, Sendable {
    public static let envelopeVersion = 1

    public let id: String
    public let ok: Bool
    public let result: JSONValue?
    public let error: DashboardWidgetBridgeError?
    public let envelopeVersion: Int

    public init(
        id: String,
        ok: Bool,
        result: JSONValue? = nil,
        error: DashboardWidgetBridgeError? = nil,
        envelopeVersion: Int = DashboardWidgetBridgeResponse.envelopeVersion
    ) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
        self.envelopeVersion = envelopeVersion
    }

    public static func success(id: String, result: JSONValue?) -> DashboardWidgetBridgeResponse {
        DashboardWidgetBridgeResponse(id: id, ok: true, result: result, error: nil)
    }

    public static func failure(
        id: String,
        error: DashboardWidgetBridgeError
    ) -> DashboardWidgetBridgeResponse {
        DashboardWidgetBridgeResponse(id: id, ok: false, result: nil, error: error)
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case id, ok, result, error, envelopeVersion }
}

/// Well-known action names for the demo host bridge. Real product surfaces
/// (dashboard mutations, agent dispatch, connector reads) should register
/// their own namespaced action names.
public enum DashboardWidgetActionNames {
    public static let echo = "host.echo"
    public static let notify = "host.notify"
}

public enum DashboardWidgetBridgeBlocked: Equatable, Sendable {
    case navigation(url: String)
    case popup(url: String?)
    case network(url: String)
    case fileAccess(url: String)
    case unknownAction(String)
    case malformedEnvelope(String)
    case missingCapability(DashboardWidgetCapability)

    public var summary: String {
        switch self {
        case .navigation(let url):
            return "Blocked navigation to \(url)."
        case .popup(let url):
            return "Blocked popup\(url.map { " to \($0)" } ?? "")."
        case .network(let url):
            return "Blocked network request to \(url)."
        case .fileAccess(let url):
            return "Blocked file access at \(url)."
        case .unknownAction(let name):
            return "Widget tried to invoke undeclared host action '\(name)'."
        case .malformedEnvelope(let detail):
            return "Widget posted a malformed bridge envelope: \(detail)"
        case .missingCapability(let capability):
            return "Widget needs capability '\(capability.rawValue)' to perform that action."
        }
    }
}
