// Protected-profile status and purpose-bound disclosure host boundary.
// These are builtins, not callbacks, so generic host-call tracing never logs
// the transient disclosed values.

import Foundation

extension HarnHostServer {
    func protectedProfileHostHandlers() -> [String: HostInvokeHandler] {
        [
            "status": { params in try self.handleProtectedProfileStatus(params) },
            "disclose": { params in try await self.handleProtectedProfileDisclosure(params) }
        ]
    }

    private func handleProtectedProfileStatus(_ params: ACPValue) throws -> ACPValue {
        guard params.objectValue?.isEmpty != false else {
            throw protectedProfileInvalidParams()
        }
        return try protectedProfileACP(ProtectedProfileManager().status())
    }

    private func handleProtectedProfileDisclosure(_ params: ACPValue) async throws -> ACPValue {
        guard let object = params.objectValue,
              Set(object.keys) == ["request", "authorization"],
              let requestObject = object["request"]?.objectValue,
              let authorizationObject = object["authorization"]?.objectValue,
              Set(requestObject.keys) == [
                  "intent_fingerprint", "provider", "operation", "environment", "recipient",
                  "purpose", "field_classes", "source", "require_reauthentication"
              ],
              Set(authorizationObject.keys) == ["method", "assurance"] else {
            throw protectedProfileInvalidParams()
        }
        let decoder = JSONDecoder()
        let request: ProtectedDisclosureRequest
        var authorization: ProtectedDisclosureAuthorization
        do {
            request = try decoder.decode(
                ProtectedDisclosureRequest.self,
                from: protectedProfileJSON(object["request"] ?? .null)
            )
            authorization = try decoder.decode(
                ProtectedDisclosureAuthorization.self,
                from: protectedProfileJSON(object["authorization"] ?? .null)
            )
        } catch {
            throw protectedProfileInvalidParams()
        }
        let managed = ExternalActionEffectivePolicy.load().managed
        let reauthenticationRequired = managed.requireReauthenticationForProfile
            || request.requireReauthentication
        if reauthenticationRequired {
            let reason = "Confirm sharing \(request.fieldClasses.count) personal detail class(es) with \(request.recipient) for \(request.purpose)"
            guard await protectedProfileReauthenticator(reason) else {
                throw HarnVMError.rpcError(
                    code: -32602,
                    message: ProtectedProfileError.reauthenticationUnavailable.localizedDescription,
                    data: nil
                )
            }
            authorization = .init(method: authorization.method, assurance: .osReauthenticated)
        }
        let policy = ProtectedDisclosurePolicy(
            requireReauthentication: managed.requireReauthenticationForProfile,
            forbidAutomaticDisclosure: managed.forbidAutomaticProfileDisclosure
        )
        do {
            return try protectedProfileACP(
                ProtectedProfileManager().disclose(request, policy: policy, authorization: authorization)
            )
        } catch {
            throw HarnVMError.rpcError(
                code: -32602,
                message: error.localizedDescription,
                data: nil
            )
        }
    }
}

private func protectedProfileJSON(_ value: ACPValue) throws -> Data {
    guard let object = ACPValueJSONBridge.jsonObject(of: value) else {
        throw protectedProfileInvalidParams()
    }
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func protectedProfileACP(_ value: some Encodable) throws -> ACPValue {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(value)
    let object = try JSONSerialization.jsonObject(with: data)
    guard let result = ACPValue(jsonObject: object) else { throw protectedProfileInvalidParams() }
    return result
}

private func protectedProfileInvalidParams() -> HarnVMError {
    HarnVMError.rpcError(
        code: -32602,
        message: "The protected profile request is invalid.",
        data: nil
    )
}
