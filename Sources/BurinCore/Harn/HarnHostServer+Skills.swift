//
//  HarnHostServer+Skills.swift
//  BurinCore
//
//  Skill-loading and host-ranked skill matching helpers.
//

import Foundation

extension HarnHostServer {
    /// ACP `skill/match` callback. Must not parse as `host.<cap>.<op>` or
    /// `callbackHostCapabilityManifest` synthesizes a `skill` capability
    /// that no pipeline may `host_call` (bc#6543).
    public static let skillMatchCallbackName = "acp.skill.match"

    struct HostSkillEntry {
        let name: String
        let body: String
        let skillDirectory: String?
        let disableModelInvocation: Bool
    }

    func handleSkillMatch(params: ACPValue?) async throws -> ACPValue {
        let payload = params ?? .object([:])
        guard let callbacks = context.hostCallbacks,
              let callback = callbacks.get(Self.skillMatchCallbackName)
        else {
            throw HarnVMError.hostCapabilityUnavailable(Self.skillMatchCallbackName)
        }
        let args = payload.objectValue?.mapValues { HarnValue.fromACPValue($0) } ?? [:]
        let result = try await callback(args)
        return normalizeSkillMatchResponse(result.toACPValue())
    }

    func handleSessionLoadSkill(params: ACPValue) async throws -> ACPValue {
        let name = params.objectValue?["name"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else {
            throw SessionSkillLoadError("Missing skill name")
        }

        let callbackName = "host.project.skills"
        guard let callbacks = context.hostCallbacks,
              let catalogCallback = callbacks.get(callbackName) else {
            throw HarnVMError.hostCapabilityUnavailable(callbackName)
        }

        let catalogResult = try await catalogCallback([:])
        let catalogEntries = extractHostSkillEntries(catalogResult)
        guard let entry = catalogEntries.first(where: { $0.name == name }) else {
            throw SessionSkillLoadError("Unknown skill '\(name)'")
        }
        if entry.disableModelInvocation {
            throw SessionSkillLoadError("Skill '\(name)' is gated to explicit user invocation")
        }
        let rendered = renderLoadedSkillBody(entry)

        return .object([
            "name": .string(name),
            "body": .string(rendered)
        ])
    }

    private func extractHostSkillEntries(_ value: HarnValue) -> [HostSkillEntry] {
        guard let items = value.asList else { return [] }
        return items.compactMap { item in
            guard let dict = item.asDict,
                  let name = dict["name"]?.asString.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else {
                return nil
            }
            return HostSkillEntry(
                name: name,
                body: dict["body"]?.asString ?? dict["prompt"]?.asString ?? "",
                skillDirectory: dict["skill_dir"]?.asString,
                disableModelInvocation: dict["disable_model_invocation"]?.asBool ?? false
            )
        }
    }

    private func renderLoadedSkillBody(_ entry: HostSkillEntry) -> String {
        var rendered = entry.body
        if let skillDirectory = entry.skillDirectory, !skillDirectory.isEmpty {
            rendered = rendered.replacingOccurrences(of: "${HARN_SKILL_DIR}", with: skillDirectory)
        }
        if let sessionId = ProcessInfo.processInfo.environment["HARN_SESSION_ID"], !sessionId.isEmpty {
            rendered = rendered.replacingOccurrences(of: "${HARN_SESSION_ID}", with: sessionId)
        }
        return rendered
    }

    private func normalizeSkillMatchResponse(_ value: ACPValue) -> ACPValue {
        if case .array(let matches) = value {
            return .object(["matches": .array(matches)])
        }
        guard let object = value.objectValue else {
            return .object(["matches": .array([])])
        }
        if let matches = object["matches"]?.arrayValue {
            return .object(["matches": .array(matches)])
        }
        if let matches = object["skills"]?.arrayValue {
            return .object(["matches": .array(matches)])
        }
        if let nested = object["result"]?.objectValue,
           let matches = nested["matches"]?.arrayValue {
            return .object(["matches": .array(matches)])
        }
        return .object(["matches": .array([])])
    }
}

private struct SessionSkillLoadError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}
