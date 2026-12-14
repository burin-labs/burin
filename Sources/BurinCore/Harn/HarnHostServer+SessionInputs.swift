import Foundation

extension HarnHostServer {
    func sessionInputHostHandlers() -> [String: HostInvokeHandler] {
        [
            "list": { _ in
                guard let inputs = self.context.sessionInputs else { return .object(["inputs": .array([])]) }
                let now = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
                let json = try inputs.descriptionJson(nowMs: now)
                return .object(["inputs": try JSONDecoder().decode(ACPValue.self, from: Data(json.utf8))])
            },
            "remove": { params in
                guard let name = params.objectValue?["name"]?.stringValue,
                      let inputs = self.context.sessionInputs else {
                    throw HarnVMError.hostCapabilityUnavailable("session_inputs.remove")
                }
                let removed = inputs.remove(name: name)
                self.context.onSessionInputsChanged?()
                return .object(["removed": .bool(removed)])
            },
            "request": { params in
                guard let name = params.objectValue?["name"]?.stringValue,
                      let inputs = self.context.sessionInputs else {
                    throw HarnVMError.hostCapabilityUnavailable("session_inputs.request")
                }
                _ = try inputs.draft(name: name, kind: .secret, retention: .session, websites: [],
                                     nowMs: UInt64(max(0, Date().timeIntervalSince1970 * 1_000)))
                self.context.onSessionInputRequested?(name)
                return .object([
                    "status": .string("needs_input"), "name": .string(name),
                    "message": .string("Add \(name) using Secrets & variables beside the composer. Its value must not be pasted into the conversation.")
                ])
            }
        ]
    }
}
