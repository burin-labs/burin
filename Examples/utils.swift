import Foundation

// Utility functions for the Burin IDE

func isEmpty(_ str: String) -> Bool {
    return str.trimmingCharacters(in: .whitespaces).count == 0
}

func toUpperCase(_ str: String) -> String {
    guard !str.isEmpty else { return str }
    return str.prefix(1).uppercased() + str.dropFirst()
}

/// Reverses the characters in the given string.
func reverse(_ str: String) -> String {
    return String(str.reversed())
}

/// Counts the number of words in the given text by splitting on spaces.
func countWords(_ text: String) -> Int {
    return text.split(separator: " ").count
}

enum FileType {
    case swift
    case typescript
    case json
    case unknown

    init(from filename: String) {
        let ext = filename.split(separator: ".").last?.lowercased() ?? ""
        switch ext {
        case "swift":
            self = .swift
        case "ts", "tsx":
            self = .typescript
        case "json":
            self = .json
        default:
            self = .unknown
        }
    }
}
