import Foundation

extension PermissionPolicyStore {
    enum PolicyLoadResult {
        case absent(path: String)
        case valid(path: String, document: [String: HarnValue])
        case invalid(PermissionPolicyError)
    }

    func loadPolicy(at path: String) -> PolicyLoadResult {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .absent(path: path)
        } catch {
            return .invalid(invalidPolicy(path: path, problem: "could not read file: \(error.localizedDescription)"))
        }

        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            return .invalid(invalidPolicy(path: path, problem: "invalid JSON: \(error.localizedDescription)"))
        }
        guard let raw = jsonToHarnValue(object).asDict else {
            return .invalid(invalidPolicy(path: path, problem: "top-level JSON value must be an object"))
        }
        do {
            try validatePersistedPolicy(raw)
            return .valid(path: path, document: normalizePolicy(raw))
        } catch PermissionPolicyError.invalidPolicy(_, let problem) {
            return .invalid(invalidPolicy(path: path, problem: problem))
        } catch {
            return .invalid(invalidPolicy(path: path, problem: error.localizedDescription))
        }
    }

    func policyForRead(_ result: PolicyLoadResult) throws -> [String: HarnValue] {
        switch result {
        case .absent:
            return emptyPolicy()
        case .valid(_, let document):
            return document
        case .invalid(let error):
            throw error
        }
    }

    func policyForExecution(
        _ result: PolicyLoadResult,
        layer: PermissionPolicyLayer
    ) -> [String: HarnValue] {
        switch result {
        case .absent:
            return emptyPolicy()
        case .valid(_, var document):
            // Only the trust overlay may carry its source; a persisted rule that
            // claims it would otherwise pass as the overlay (#12386).
            document["rules"] = .list((document["rules"]?.asList ?? []).map { rule in
                guard var fields = rule.asDict,
                      fields["source"]?.asString == Self.untrustedWorkspaceRuleSource
                else { return rule }
                fields.removeValue(forKey: "source")
                return .dict(fields)
            })
            return document
        case .invalid(let error):
            let id = layer == .user
                ? "invalid-user-permission-policy"
                : "invalid-workspace-permission-policy"
            return [
                "version": .int(1),
                "rules": .list([
                    PermissionPolicyRule(
                        id: id,
                        action: .deny,
                        match: PermissionPolicyMatch(fields: ["tool": .string("*")]),
                        reason: error.localizedDescription,
                        source: "burin-invalid-permission-policy"
                    ).harnValue
                ])
            ]
        }
    }

    func normalizePolicy(_ raw: [String: HarnValue]) -> [String: HarnValue] {
        var policy = raw
        policy["version"] = .int(1)
        policy["rules"] = .list((raw["rules"]?.asList ?? []).compactMap(normalizeRule))
        return policy
    }

    private func validatePersistedPolicy(_ raw: [String: HarnValue]) throws {
        try validateDocumentKeys(raw)
        try validateDocumentScalars(raw)
        try validateDocumentStringLists(raw)
        try validateDocumentRepeatPolicy(raw)
        try validateDocumentRules(raw)
    }

    private func validateDocumentKeys(_ raw: [String: HarnValue]) throws {
        let recognized = Set([
            "version", "managed", "locked", "rules", "auto_approve", "auto_deny",
            "require_approval", "write_path_allowlist", "external_roots",
            "allow_external_paths", "allow_sensitive_paths", "repeat_limit", "repeat_action"
        ])
        if let key = raw.keys.first(where: { !recognized.contains($0) }) {
            throw invalidPolicy(problem: "document contains unknown field \(key)")
        }
    }

    private func validateDocumentScalars(_ raw: [String: HarnValue]) throws {
        if let version = raw["version"], version != .int(1) {
            throw invalidPolicy(problem: "version must be the integer 1")
        }
        for key in ["managed", "locked", "allow_external_paths", "allow_sensitive_paths"] {
            if let value = raw[key] {
                guard case .bool = value else {
                    throw invalidPolicy(problem: "\(key) must be a boolean")
                }
            }
        }
    }

    private func validateDocumentStringLists(_ raw: [String: HarnValue]) throws {
        let keys = [
            "auto_approve", "auto_deny", "require_approval", "write_path_allowlist",
            "external_roots"
        ]
        for key in keys {
            if let value = raw[key] {
                guard let values = value.asList, values.allSatisfy({ $0.stringValue != nil }) else {
                    throw invalidPolicy(problem: "\(key) must be an array of strings")
                }
            }
        }
    }

    private func validateDocumentRepeatPolicy(_ raw: [String: HarnValue]) throws {
        if let value = raw["repeat_limit"], value.asInt.map({ $0 >= 0 }) != true {
            throw invalidPolicy(problem: "repeat_limit must be a non-negative integer")
        }
        if let value = raw["repeat_action"],
           value.stringValue.flatMap(PermissionPolicyAction.init(rawValue:)) == nil {
            throw invalidPolicy(problem: "repeat_action must be allow, ask, or deny")
        }
    }

    private func validateDocumentRules(_ raw: [String: HarnValue]) throws {
        guard let rulesValue = raw["rules"] else { return }
        guard let rules = rulesValue.asList else {
            throw invalidPolicy(problem: "rules must be an array")
        }
        for (index, rule) in rules.enumerated() {
            do {
                try validatePersistedRule(rule)
            } catch PermissionPolicyError.invalidPolicy(_, let problem) {
                throw invalidPolicy(problem: "rules[\(index)].\(problem)")
            }
        }
    }

    private func validatePersistedRule(_ value: HarnValue) throws {
        guard let object = value.asDict else {
            throw invalidPolicy(problem: "rule must be an object")
        }
        try validateRuleKeys(object)
        let matchValue = try persistedMatchValue(object)
        try validateRuleMetadata(object)
        try validatePersistedMatch(matchValue)
        try validatePortableApprovalMemory(object, matchValue: matchValue)
    }

    private func validateRuleKeys(_ object: [String: HarnValue]) throws {
        let recognized = Set([
            "id", "action", "match", "allow", "ask", "deny", "reason", "source", "created_at",
            "approval_memory_family"
        ])
        if let key = object.keys.first(where: { !recognized.contains($0) }) {
            throw invalidPolicy(problem: "rule contains unknown field \(key)")
        }
    }

    private func persistedMatchValue(_ object: [String: HarnValue]) throws -> HarnValue {
        let shorthands = ["allow", "ask", "deny"].filter { object[$0] != nil }
        if let rawAction = object["action"] {
            guard shorthands.isEmpty else {
                throw invalidPolicy(problem: "action/match form cannot include allow, ask, or deny shorthand")
            }
            guard let text = rawAction.stringValue,
                  PermissionPolicyAction(rawValue: text) != nil else {
                throw invalidPolicy(problem: "action must be allow, ask, or deny")
            }
            guard let value = object["match"] else {
                throw invalidPolicy(problem: "match is required")
            }
            return value
        }
        guard object["match"] == nil else {
            throw invalidPolicy(problem: "match requires an explicit action")
        }
        guard shorthands.count == 1,
              PermissionPolicyAction(rawValue: shorthands[0]) != nil,
              let value = object[shorthands[0]] else {
            throw invalidPolicy(problem: "exactly one of allow, ask, or deny is required")
        }
        return value
    }

    private func validateRuleMetadata(_ object: [String: HarnValue]) throws {
        if let id = object["id"], id.stringValue?.isEmpty != false {
            throw invalidPolicy(problem: "id must be a non-empty string")
        }
        for key in ["reason", "source", "created_at"] where object[key] != nil {
            if object[key]?.stringValue == nil {
                throw invalidPolicy(problem: "\(key) must be a string")
            }
        }
    }

    private func validatePortableApprovalMemory(
        _ object: [String: HarnValue],
        matchValue: HarnValue
    ) throws {
        guard let familyValue = object["approval_memory_family"] else { return }
        guard let family = familyValue.stringValue,
              family.hasPrefix("sha256:"), family.count == 71,
              family.dropFirst(7).allSatisfy({ $0.isHexDigit }),
              object["source"]?.asString == Self.approvalMemorySource,
              object["action"]?.asString == PermissionPolicyAction.allow.rawValue,
              let match = matchValue.asDict,
              Set(match.keys) == Set(["tool", "path"]) else {
            throw invalidPolicy(problem: "approval_memory_family requires an in-flow allow with tool and path")
        }
        let paths = match["path"]?.asList?.compactMap(\.stringValue)
            ?? match["path"]?.stringValue.map { [$0] } ?? []
        guard !paths.isEmpty, paths.allSatisfy({ path in
            let components = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            return !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("\\")
                && !components.contains("..") && !components.contains(".")
                && !(path.count >= 2 && path[path.index(after: path.startIndex)] == ":")
        }) else {
            throw invalidPolicy(problem: "portable approval memory path must stay root-relative")
        }
    }

    private func validatePersistedMatch(_ value: HarnValue) throws {
        guard let match = value.asDict else {
            throw invalidPolicy(problem: "match must be an object")
        }
        let recognized = Set([
            "invocation_sha256",
            "tool", "tool_kind", "side_effect", "path", "command", "command_identity",
            "url", "domain", "method", "mcp_server", "mcp_tool", "agent", "persona",
            "mode", "env_mode", "capability"
        ])
        for (key, field) in match {
            if key == "repeat_count_gte" {
                guard field.asInt.map({ $0 >= 0 }) == true else {
                    throw invalidPolicy(problem: "match.repeat_count_gte must be a non-negative integer")
                }
            } else if !recognized.contains(key) {
                throw invalidPolicy(problem: "match contains unknown field \(key)")
            } else if !validPersistedMatchField(field) {
                throw invalidPolicy(problem: "match.\(key) must be a string or non-empty array of strings")
            }
        }
    }

    private func validPersistedMatchField(_ field: HarnValue) -> Bool {
        let validString = field.stringValue.map { !$0.isEmpty } == true
        let validList = field.asList.map {
            !$0.isEmpty && $0.allSatisfy { $0.stringValue.map { !$0.isEmpty } == true }
        } == true
        return validString || validList
    }

    private func normalizeRule(_ value: HarnValue) -> HarnValue? {
        guard let object = value.asDict else { return nil }
        let action = object["action"]?.asString
            ?? (object["allow"] != nil ? "allow" : nil)
            ?? (object["ask"] != nil ? "ask" : nil)
            ?? (object["deny"] != nil ? "deny" : nil)
            ?? "ask"
        guard let parsedAction = PermissionPolicyAction(rawValue: action) else { return nil }
        let match = object["match"]?.asDict
            ?? object[parsedAction.rawValue]?.asDict
            ?? [:]
        let rule = PermissionPolicyRule(
            id: object["id"]?.asString ?? stableRuleID(action: parsedAction, match: match),
            action: parsedAction,
            match: PermissionPolicyMatch(fields: match),
            reason: object["reason"]?.asString,
            source: object["source"]?.asString,
            createdAt: object["created_at"]?.asString,
            approvalMemoryFamily: object["approval_memory_family"]?.asString
        )
        return rule.harnValue
    }

    private func invalidPolicy(path: String = "", problem: String) -> PermissionPolicyError {
        .invalidPolicy(path: path, problem: problem)
    }

    private func emptyPolicy() -> [String: HarnValue] {
        ["version": .int(1), "rules": .list([])]
    }
}
