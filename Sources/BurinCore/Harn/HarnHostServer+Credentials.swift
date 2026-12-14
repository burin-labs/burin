import Foundation

extension HarnHostServer {
    func handleCredentialsGet(
        account: String,
        environmentNames value: ACPValue?,
        service: CredentialService
    ) -> ACPValue {
        let names: [String]
        switch DeclaredCredentialEnvironment.names(from: value) {
        case .success(let parsedNames):
            names = parsedNames
        case .failure(let message):
            return .object(["error": .string(message)])
        }

        for name in names {
            if let value = ProcessInfo.processInfo.environment[name]?
                .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return credentialResult(account: account, value: value, source: "environment:\(name)")
            }
        }
        for name in names {
            if let value = environment.credentialEnvironment[name]?
                .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return credentialResult(account: account, value: value, source: "dotenv:\(name)")
            }
        }
        guard let value = service.get(account) else {
            return .object(["account": .string(account), "value": .null])
        }
        return .object(["account": .string(account), "value": .string(value)])
    }

    private func credentialResult(account: String, value: String, source: String) -> ACPValue {
        .object([
            "account": .string(account),
            "source": .string(source),
            "value": .string(value)
        ])
    }
}
