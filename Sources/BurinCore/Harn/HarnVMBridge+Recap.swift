import Foundation

extension HarnVMBridge {
    /// Read the runtime-owned projection before releasing the ACP session.
    public func canonicalRecap() async throws -> HarnSessionRecapAvailability {
        guard let sessionId else { throw HarnVMError.cancelled }
        let result = try await sendRequest(
            method: HarnACPDispatchedMethod.harnSessionRecapQuery.rawValue,
            params: .object(["sessionId": .string(sessionId), "limit": .int(4096)]),
            timeout: 10
        )
        return try JSONDecoder().decode(HarnSessionRecapAvailability.self, from: JSONEncoder().encode(result))
    }
}
