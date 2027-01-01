import Foundation
import BurinHostCoreBindings

extension LocalAgentServerClient {
    public func synchronizeSessionInputs(_ inputs: HostSessionInputs, sessionID: String) async throws {
        let now = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
        let frames = try inputs.privateControlFrames(sessionId: sessionID, nowMs: now)
        if frames.isEmpty { return }
        let local = baseURL.scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(baseURL.host ?? "")
        let authenticatedHTTPS = baseURL.scheme == "https" && apiKey != nil
        guard local || authenticatedHTTPS, baseURL.user == nil, baseURL.password == nil else {
            throw HarnVMError.sessionInputTransferFailed
        }
        do {
            for frame in frames {
                let params = try JSONDecoder().decode(ACPValue.self, from: Data(frame.utf8))
                guard case .object(let fields) = params, let command = fields["command"] else {
                    throw HarnVMError.sessionInputTransferFailed
                }
                let response = try await requestJSON(method: "POST", path: "v1/sessions/\(Self.livePathComponent(sessionID))/inputs",
                                                     payload: command, privateInput: true)
                try SessionInputTransfer.validate(response)
            }
        } catch {
            throw HarnVMError.sessionInputTransferFailed
        }
    }

    private static func livePathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

enum SessionInputTransfer {
    static func validate(_ response: ACPValue) throws {
        guard case .object(let fields) = response, case .some(.bool) = fields["applied"] else {
            throw HarnVMError.sessionInputTransferFailed
        }
    }
}
