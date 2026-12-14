//
//  UserProfileFormat.swift
//  BurinCore
//
//  Formatter/parser for Harn-compatible USER_PROFILE.md files.
//

import Foundation

public struct UserProfileBullet: Equatable, Identifiable, Sendable {
    public let id: String
    public let text: String

    public init(text: String) {
        self.text = text
        self.id = text
    }
}

public enum UserProfileFormat {
    public static func appendBullet(
        _ bullet: String,
        to prior: String,
        date: Date = Date()
    ) -> (body: String, deduplicated: Bool) {
        let trimmed = bullet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (prior, false)
        }

        if prior.contains("- \(trimmed)") {
            return (prior, true)
        }

        let header = "\n\n## Auto-learned \(localDateString(date))\n"
        let addition = prior.contains(header)
            ? "- \(trimmed)\n"
            : "\(header)- \(trimmed)\n"
        return (prior.isEmpty ? addition : prior + addition, false)
    }

    public static func bullets(in body: String) -> [UserProfileBullet] {
        body.split(separator: "\n", omittingEmptySubsequences: false).compactMap { rawLine in
            let line = String(rawLine)
            guard line.hasPrefix("- ") else { return nil }
            let text = String(line.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return UserProfileBullet(text: text)
        }
    }

    public static func removingBullet(_ bullet: String, from body: String) -> String {
        let trimmed = bullet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return body }

        var lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lines.removeAll { $0 == "- \(trimmed)" }
        lines = removeEmptyAutoLearnedSections(from: lines)

        let joined = lines.joined(separator: "\n")
        return joined.isEmpty || joined.hasSuffix("\n") ? joined : joined + "\n"
    }

    private static func removeEmptyAutoLearnedSections(from lines: [String]) -> [String] {
        var output: [String] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("## Auto-learned ") {
                var next = index + 1
                while next < lines.count && lines[next].isEmpty {
                    next += 1
                }
                if next >= lines.count || lines[next].hasPrefix("## Auto-learned ") {
                    index += 1
                    continue
                }
            }
            output.append(line)
            index += 1
        }

        while output.first?.isEmpty == true {
            output.removeFirst()
        }
        return output
    }

    private static func localDateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
