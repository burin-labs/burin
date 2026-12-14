import Foundation

extension HarnVMBridge {
    func setAcpModeCode(sessionId: String) async throws {
        _ = try await sendRequest(method: "session/set_mode", params: .object([
            "sessionId": .string(sessionId),
            "modeId": .string("code")
        ]))
    }
}
