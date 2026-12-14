//
//  HarnPromptAnchorAudit.swift
//  BurinCore
//
//  Debug-only guardrails for keeping workspace anchors out of LLM system prompts.
//

import Foundation

enum HarnPromptAnchorAudit {
    static func workspaceAnchorTokens(projectRoot: String) -> [String] {
        let normalizedRoot = (projectRoot as NSString).standardizingPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedRoot.isEmpty, normalizedRoot != "." else { return [] }

        var tokens = [normalizedRoot]
        let displayName = URL(fileURLWithPath: normalizedRoot).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if shouldIncludeDisplayName(displayName) {
            tokens.append(displayName)
        }
        return Array(Set(tokens)).sorted()
    }

    static func firstSystemPromptViolation(metadata: [String: Any], tokens: [String]) -> String? {
        let normalizedTokens = tokens
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !normalizedTokens.isEmpty else { return nil }
        return firstSystemPromptViolation(in: metadata, tokens: normalizedTokens)
    }

    private static func shouldIncludeDisplayName(_ displayName: String) -> Bool {
        if displayName.count >= 8 { return true }
        return displayName.count >= 6
            && displayName.rangeOfCharacter(from: CharacterSet(charactersIn: "-_. ")) != nil
    }

    private static func firstSystemPromptViolation(in value: Any, tokens: [String]) -> String? {
        if let dict = value as? [String: Any] {
            if isSystemMessage(dict) {
                return firstStringViolation(in: dict, tokens: tokens)
            }
            for (key, child) in dict {
                if isSystemPromptKey(key),
                   let token = firstStringViolation(in: child, tokens: tokens) {
                    return token
                }
                if let token = firstSystemPromptViolation(in: child, tokens: tokens) {
                    return token
                }
            }
        } else if let list = value as? [Any] {
            for child in list {
                if let token = firstSystemPromptViolation(in: child, tokens: tokens) {
                    return token
                }
            }
        }
        return nil
    }

    private static func firstStringViolation(in value: Any, tokens: [String]) -> String? {
        if let string = value as? String {
            return tokens.first { string.contains($0) }
        }
        if let dict = value as? [String: Any] {
            for child in dict.values {
                if let token = firstStringViolation(in: child, tokens: tokens) {
                    return token
                }
            }
        } else if let list = value as? [Any] {
            for child in list {
                if let token = firstStringViolation(in: child, tokens: tokens) {
                    return token
                }
            }
        }
        return nil
    }

    private static func isSystemMessage(_ dict: [String: Any]) -> Bool {
        guard let role = dict["role"] as? String else { return false }
        return role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "system"
    }

    private static func isSystemPromptKey(_ key: String) -> Bool {
        let normalized = key
            .filter { $0.isLetter || $0.isNumber }
            .lowercased()
        return normalized == "system" || normalized == "systemprompt"
    }
}
