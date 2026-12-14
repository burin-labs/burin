//
//  ConversationManager+SkillDogfood.swift
//  burin
//
//  IDE wiring for the shared Harn skill dogfood report.
//

import Foundation
import BurinCore

extension ConversationManager {
    struct SkillsDogfoodRequest: Equatable {
        var headlessProbe = false
        var liveHeadless = false
        var headlessBinary: String?
        var fixture: String?
        var skillName: String?
        var model: String?
        var timeoutSeconds = 180
        var repeatCount: Int?

        var pipelineTimeout: TimeInterval {
            max(60, TimeInterval(timeoutSeconds) + 45)
        }

        func pipelineInput(projectRoot: String) -> HarnValue {
            var input: [String: HarnValue] = [
                "action": .string("dogfood"),
                "output_format": .string("text"),
                "project_root": .string(projectRoot),
                "headless_probe": .bool(headlessProbe),
                "live_headless": .bool(liveHeadless),
                "timeout_seconds": .int(timeoutSeconds)
            ]
            insert(headlessBinary, for: "headless_binary", into: &input)
            insert(fixture, for: "fixture", into: &input)
            insert(skillName, for: "skill_name", into: &input)
            insert(model, for: "model", into: &input)
            if let repeatCount {
                input["repeat"] = .int(repeatCount)
            }
            return .dict(input)
        }

        private func insert(_ value: String?, for key: String, into input: inout [String: HarnValue]) {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty
            else {
                return
            }
            input[key] = .string(trimmed)
        }
    }

    static func skillsDogfoodRequest(from tokens: [String]) throws -> SkillsDogfoodRequest {
        var request = SkillsDogfoodRequest()
        var index = 2
        while index < tokens.count {
            let token = tokens[index]
            switch token {
            case "--headless-probe":
                request.headlessProbe = true
                index += 1
            case "--live-headless":
                request.liveHeadless = true
                index += 1
            default:
                let option = try dogfoodOptionValue(tokens: tokens, index: index)
                switch option.flag {
                case "--headless-binary":
                    request.headlessBinary = option.value
                case "--fixture":
                    request.fixture = option.value
                case "--skill":
                    request.skillName = option.value
                case "--model":
                    request.model = option.value
                case "--timeout-seconds":
                    request.timeoutSeconds = try positiveDogfoodTimeout(option.value)
                case "--repeat", "--trials":
                    request.repeatCount = try positiveDogfoodInteger(option.value, flag: option.flag)
                default:
                    throw SkillsDogfoodParseError("Unknown /skills dogfood argument: \(token)")
                }
                index = option.nextIndex
            }
        }
        let model = request.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.liveHeadless && model?.isEmpty != false {
            throw SkillsDogfoodParseError("--live-headless requires --model and an acquired eval/headless lane.")
        }
        return request
    }

    static func runSkillsDogfoodPipeline(
        projectRoot: String,
        request: SkillsDogfoodRequest
    ) async -> String {
        guard !projectRoot.isEmpty else {
            return "Open a project before running skill dogfood."
        }
        let runner = LightweightPipelineRunner(projectRoot: projectRoot)
        let response = try? await runner.run(
            pipeline: "workspace/skills",
            input: request.pipelineInput(projectRoot: projectRoot),
            timeout: request.pipelineTimeout
        )
        let trimmed = response?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return "skills dogfood: Harn pipeline did not return a result."
        }
        return trimmed
    }

    private static func dogfoodOptionValue(
        tokens: [String],
        index: Int
    ) throws -> DogfoodOptionValue {
        let token = tokens[index]
        for flag in ["--headless-binary", "--fixture", "--skill", "--model", "--timeout-seconds", "--repeat", "--trials"] {
            if token == flag {
                guard index + 1 < tokens.count else {
                    throw SkillsDogfoodParseError("\(flag) requires a value.")
                }
                let value = tokens[index + 1]
                return try DogfoodOptionValue(
                    flag: flag,
                    value: nonEmptyDogfoodValue(flag: flag, value: value),
                    nextIndex: index + 2
                )
            }
            let prefix = "\(flag)="
            if token.hasPrefix(prefix) {
                let value = String(token.dropFirst(prefix.count))
                return try DogfoodOptionValue(
                    flag: flag,
                    value: nonEmptyDogfoodValue(flag: flag, value: value),
                    nextIndex: index + 1
                )
            }
        }
        throw SkillsDogfoodParseError("Unknown /skills dogfood argument: \(token)")
    }

    private static func nonEmptyDogfoodValue(flag: String, value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SkillsDogfoodParseError("\(flag) requires a value.")
        }
        return trimmed
    }

    private static func positiveDogfoodTimeout(_ value: String) throws -> Int {
        try positiveDogfoodInteger(value, flag: "--timeout-seconds")
    }

    private static func positiveDogfoodInteger(_ value: String, flag: String) throws -> Int {
        guard let parsed = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              parsed > 0
        else {
            throw SkillsDogfoodParseError("\(flag) must be a positive integer.")
        }
        return parsed
    }
}

private struct DogfoodOptionValue {
    let flag: String
    let value: String
    let nextIndex: Int
}

private struct SkillsDogfoodParseError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        String(localized: "\(message)\n\(ConversationManager.skillsUsage)")
    }
}
