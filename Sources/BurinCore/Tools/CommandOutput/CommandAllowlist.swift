import Foundation

/// Matches explicit executable preapprovals, rejecting command substitutions and output to files.
/// Harn's execution policy runs before native consent and remains authoritative.
public struct CommandAllowlist: Sendable {
    private let commands: Set<String>

    public init(commands: [String]) {
        self.commands = Set(commands)
    }

    public func covers(_ command: String) -> Bool {
        guard !commands.isEmpty, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let segments = splitChainedCommand(command).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !segments.isEmpty && segments.allSatisfy { segment in
            guard !hidesAnotherCommandOrWritesAFile(segment) else { return false }
            var expectCommand = true
            for token in shellWords(in: segment) {
                if token == "|" {
                    guard !expectCommand else { return false }
                    expectCommand = true
                } else if expectCommand {
                    guard !token.contains("="), commands.contains(token) else { return false }
                    expectCommand = false
                }
            }
            return !expectCommand
        }
    }

    private func hidesAnotherCommandOrWritesAFile(_ segment: String) -> Bool {
        let chars = Array(segment)
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaping = false
        for index in chars.indices {
            let ch = chars[index]
            let next = index + 1 < chars.count ? chars[index + 1] : nil
            if escaping { escaping = false; continue }
            if ch == "\\" && !inSingleQuote { escaping = true; continue }
            if ch == "'" && !inDoubleQuote { inSingleQuote.toggle(); continue }
            if inSingleQuote { continue }
            if ch == "\"" { inDoubleQuote.toggle(); continue }
            if ch == "\u{0060}" || (ch == "$" && next == "(") { return true }
            if inDoubleQuote { continue }
            if (ch == "<" || ch == ">") && next == "(" { return true }
            if ch == ">" {
                // Only numeric descriptor duplication, such as 2>&1, is inert.
                guard next == "&", index > 0, Self.isASCIIDigit(chars[index - 1]),
                      index + 2 < chars.count, Self.isASCIIDigit(chars[index + 2]) else {
                    return true
                }
                var end = index + 2
                while end < chars.count && Self.isASCIIDigit(chars[end]) { end += 1 }
                if end < chars.count {
                    let boundary = chars[end]
                    if !boundary.isWhitespace && boundary != "|" && boundary != ";" && boundary != "&" {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        character >= "0" && character <= "9"
    }

    private func shellWords(in command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaping = false

        func flushCurrent() {
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }

        for ch in command {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if ch == "\\" && !inSingleQuote {
                escaping = true
                continue
            }
            if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
                continue
            }
            if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
                continue
            }
            if !inSingleQuote && !inDoubleQuote {
                if ch.isWhitespace {
                    flushCurrent()
                    continue
                }
                if ch == "|" {
                    flushCurrent()
                    tokens.append("|")
                    continue
                }
            }
            current.append(ch)
        }
        if escaping { current.append("\\") }
        flushCurrent()
        return tokens
    }

    private func splitChainedCommand(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaping = false
        let chars = Array(command)
        var index = 0

        func appendSegment() {
            segments.append(current)
            current = ""
        }

        func previousNonWhitespaceIndex(before index: Int) -> Int? {
            guard index > 0 else { return nil }
            var candidate = index - 1
            while candidate >= 0 {
                if !chars[candidate].isWhitespace { return candidate }
                if candidate == 0 { return nil }
                candidate -= 1
            }
            return nil
        }

        while index < chars.count {
            let ch = chars[index]
            if escaping {
                current.append(ch)
                escaping = false
                index += 1
                continue
            }
            if ch == "\\" && !inSingleQuote {
                escaping = true
                current.append(ch)
                index += 1
                continue
            }
            if ch == "'" && !inDoubleQuote { inSingleQuote.toggle(); current.append(ch); index += 1; continue }
            if ch == "\"" && !inSingleQuote { inDoubleQuote.toggle(); current.append(ch); index += 1; continue }
            if !inSingleQuote && !inDoubleQuote {
                if ch == ";" || ch.isNewline {
                    appendSegment()
                    index += 1
                    continue
                }
                if (ch == "&" || ch == "|") && index + 1 < chars.count && chars[index + 1] == ch {
                    appendSegment()
                    index += 2
                    continue
                }
                if ch == "&" {
                    let previous = previousNonWhitespaceIndex(before: index).map { chars[$0] }
                    let next = index + 1 < chars.count ? chars[index + 1] : nil
                    if previous != ">" && previous != "<" && previous != "|" && next != ">" {
                        appendSegment()
                        index += 1
                        continue
                    }
                }
            }
            current.append(ch)
            index += 1
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { segments.append(current) }
        return segments
    }
}
