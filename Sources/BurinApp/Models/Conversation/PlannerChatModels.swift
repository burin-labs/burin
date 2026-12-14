//
//  PlannerChatModels.swift
//  burin
//

import Foundation
import BurinCore

struct PendingPlannerQuestion: Identifiable, Equatable {
    let id: UUID
    let request: AgentQuestionRequest
    var type: String { request.type }
}

struct PlannerPlan: Equatable {
    struct Grounding: Identifiable, Equatable {
        let id = UUID()
        let path: String
        let role: String
        let why: String

        var displayText: String {
            let parts = [path, role, why].filter { !$0.isEmpty }
            return parts.joined(separator: " - ")
        }
    }

    let mode: String
    let direction: String
    let targets: [String]
    let grounding: [Grounding]
    let tasks: [String]
    let verification: [String]
    let ready: Bool

    /// The plan's `mode` in plain words. An unknown mode is hidden rather than
    /// shown raw.
    var modeLabel: String? {
        switch mode {
        case "fast_execute": String(localized: "Quick change")
        case "plan_then_execute": String(localized: "Planned change")
        default: nil
        }
    }
}

enum PlannerPlanParser {
    static func parse(_ rawText: String) -> PlannerPlan? {
        let normalized = stripCodeFence(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, let data = normalized.data(using: .utf8) else { return nil }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parse(root)
    }

    /// The plan as the typed value the pipeline reads, so an approval travels
    /// as input rather than as prose the pipeline has to recognize.
    static func document(_ rawText: String) -> HarnValue? {
        let normalized = stripCodeFence(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = normalized.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = ACPValue(jsonObject: root)
        else { return nil }
        return HarnValue.fromACPValue(value)
    }

    static func parse(_ root: [String: Any]) -> PlannerPlan? {
        let direction = string(root["direction"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let tasks = stringList(root["tasks"])
        let targets = stringList(root["targets"])
        let verification = stringList(root["verification"])
        guard !direction.isEmpty || !tasks.isEmpty || !targets.isEmpty else { return nil }
        return PlannerPlan(
            mode: string(root["mode"]),
            direction: direction.isEmpty ? "Plan ready for review" : direction,
            targets: targets,
            grounding: groundingList(root["grounding"]),
            tasks: tasks,
            verification: verification,
            ready: bool(root["ready"])
        )
    }

    private static func stripCodeFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return text }
        var lines = trimmed.components(separatedBy: .newlines)
        guard lines.count >= 2 else { return text }
        lines.removeFirst()
        if lines.last?.trimmingCharacters(in: .whitespacesAndNewlines) == "```" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private static func string(_ value: Any?) -> String {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            return number.stringValue
        case let dict as [String: Any]:
            return compactJSONString(dict)
        case let list as [Any]:
            return list.map { string($0) }.filter { !$0.isEmpty }.joined(separator: ", ")
        default:
            return ""
        }
    }

    private static func bool(_ value: Any?) -> Bool {
        switch value {
        case let bool as Bool:
            return bool
        case let number as NSNumber:
            return number.boolValue
        case let string as String:
            return ["true", "yes", "1"].contains(string.lowercased())
        default:
            return false
        }
    }

    private static func stringList(_ value: Any?) -> [String] {
        if let list = value as? [Any] {
            return list.map { string($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        let single = string(value).trimmingCharacters(in: .whitespacesAndNewlines)
        return single.isEmpty ? [] : [single]
    }

    private static func groundingList(_ value: Any?) -> [PlannerPlan.Grounding] {
        guard let list = value as? [Any] else {
            let single = string(value).trimmingCharacters(in: .whitespacesAndNewlines)
            return single.isEmpty ? [] : [PlannerPlan.Grounding(path: "", role: "", why: single)]
        }
        return list.compactMap { item in
            if let dict = item as? [String: Any] {
                let path = string(dict["path"]).trimmingCharacters(in: .whitespacesAndNewlines)
                let role = string(dict["role"]).trimmingCharacters(in: .whitespacesAndNewlines)
                let why = string(dict["why"] ?? dict["reason"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !path.isEmpty || !role.isEmpty || !why.isEmpty else { return nil }
                return PlannerPlan.Grounding(path: path, role: role, why: why)
            }
            let text = string(item).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : PlannerPlan.Grounding(path: "", role: "", why: text)
        }
    }

    private static func compactJSONString(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        return string
    }
}
