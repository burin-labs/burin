import Foundation
import BurinHostCoreBindings

extension HarnVMBridge {
    /// Values travel only over the private control pipe. Pipeline input and
    /// transcript reminders carry metadata through Harn's own input tools.
    public func synchronizeSessionInputs(_ inputs: HostSessionInputs) async throws {
        guard let sessionId else { throw HarnVMError.sessionInputTransferFailed }
        let now = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
        for frame in try inputs.privateControlFrames(sessionId: sessionId, nowMs: now) {
            let params = try JSONDecoder().decode(ACPValue.self, from: Data(frame.utf8))
            let response = try await sendRequest(method: ACPAgentMethod.sessionInputs.rawValue, params: params)
            guard case .object(let fields) = response, case .some(.bool) = fields["applied"] else {
                throw HarnVMError.sessionInputTransferFailed
            }
        }
    }
}
