import Foundation
import BurinHostCoreBindings

extension PermissionPolicyStore {
    func removeStoredRule(id: String, layer: PermissionPolicyLayer) throws -> Bool {
        try mapStoreError {
            try BurinHostCoreBindings.removePermissionPolicyRule(
                projectRoot: projectRoot, policyPath: policyPath(for: layer),
                layer: storedLayer(layer), ruleId: id,
                workspaceTrusted: workspaceTrust.allowsProjectCapabilities
            )
        }
    }

    func persistRule(_ rule: PermissionPolicyRule, layer: PermissionPolicyLayer) throws -> PermissionPolicyRule {
        let data = try JSONSerialization.data(withJSONObject: harnValueToJSON(rule.harnValue))
        guard let ruleJSON = String(bytes: data, encoding: .utf8) else {
            throw PermissionPolicyError.invalidPolicy(
                path: policyPath(for: layer), problem: "Permission rule is not valid UTF-8"
            )
        }
        let json = try mapStoreError {
            try BurinHostCoreBindings.rememberPermissionPolicyRule(
                projectRoot: projectRoot, policyPath: policyPath(for: layer), layer: storedLayer(layer),
                ruleJson: ruleJSON,
                workspaceTrusted: workspaceTrust.allowsProjectCapabilities,
                nowIso: ISO8601DateFormatter().string(from: Date())
            )
        }
        let value = try JSONDecoder().decode(ACPValue.self, from: Data(json.utf8))
        guard let stored = Self.storedRule(from: HarnValue.fromACPValue(value)) else {
            throw PermissionPolicyError.invalidPolicy(
                path: policyPath(for: layer), problem: "Stored permission rule is invalid"
            )
        }
        return stored
    }

    static func storedRule(from value: HarnValue) -> PermissionPolicyRule? {
        guard let fields = value.asDict,
              let id = fields["id"]?.asString,
              let actionRaw = fields["action"]?.asString,
              let action = PermissionPolicyAction(rawValue: actionRaw),
              let match = fields["match"]?.asDict else { return nil }
        return PermissionPolicyRule(
            id: id, action: action, match: PermissionPolicyMatch(fields: match),
            reason: fields["reason"]?.asString, source: fields["source"]?.asString,
            createdAt: fields["created_at"]?.asString,
            approvalMemoryFamily: fields["approval_memory_family"]?.asString
        )
    }

    private func storedLayer(_ layer: PermissionPolicyLayer) -> BurinHostCoreBindings.StoredPolicyLayer {
        layer == .user ? .user : .workspace
    }

    private func mapStoreError<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch let error as BurinHostCoreBindings.PolicyStoreError {
            switch error {
            case .ManagedPolicy(let layer):
                throw PermissionPolicyError.managedPolicy(layer: layer == .user ? .user : .workspace)
            case .WorkspaceAllowUnsupported:
                throw PermissionPolicyError.workspaceAllowUnsupported
            case .WorkspaceUntrusted:
                throw PermissionPolicyError.workspaceUntrusted
            case .InvalidPolicy(let path, let problem):
                throw PermissionPolicyError.invalidPolicy(path: path, problem: problem)
            case .Storage:
                throw error
            }
        }
    }
}
