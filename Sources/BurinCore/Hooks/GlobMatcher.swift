//
//  GlobMatcher.swift
//  BurinCore
//
//  One owner for "does this glob match this path".
//
//  `**` crosses `/`, `*` does not, `?` is one character, and a standardized-path
//  candidate is tried so `./foo` and `foo` agree. `src/**/*.swift` matches
//  `src/nested/foo.swift` and does not match `src/foo.swift` (the slash after
//  `**` is literal). Callers that want `*.tex` to match an absolute path pass
//  `matchBasename`.
//  match an absolute path pass `matchBasename`. A lone `*` meaning "match
//  everything" is a caller convention (hooks, permission rules), not this
//  matcher — `*` here is one path segment.
//

import Foundation

public struct GlobMatcher: Sendable {
    public struct Options: Sendable, Equatable {
        public var matchBasename: Bool

        public init(matchBasename: Bool = false) {
            self.matchBasename = matchBasename
        }

        public static let matchBasename = Options(matchBasename: true)
    }

    private let regex: NSRegularExpression?
    private let options: Options

    public init(pattern: String, options: Options = Options()) {
        regex = try? NSRegularExpression(pattern: Self.regexPattern(for: pattern))
        self.options = options
    }

    public func matches(_ path: String) -> Bool {
        guard let regex else { return false }
        var candidates = [path, standardizedPath(path)]
        if options.matchBasename {
            let base = (path as NSString).lastPathComponent
            candidates.append(base)
            candidates.append(standardizedPath(base))
        }
        return candidates.contains { candidate in
            let range = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
            return regex.firstMatch(in: candidate, options: [], range: range) != nil
        }
    }

    private func standardizedPath(_ path: String) -> String {
        let normalized = (path as NSString).standardizingPath
        if normalized.hasPrefix("./") {
            return String(normalized.dropFirst(2))
        }
        return normalized
    }

    private static func regexPattern(for glob: String) -> String {
        var pattern = "^"
        var index = glob.startIndex
        while index < glob.endIndex {
            let character = glob[index]
            if character == "*" {
                let nextIndex = glob.index(after: index)
                if nextIndex < glob.endIndex, glob[nextIndex] == "*" {
                    pattern += ".*"
                    index = glob.index(after: nextIndex)
                } else {
                    pattern += "[^/]*"
                    index = nextIndex
                }
                continue
            }

            switch character {
            case "?":
                pattern += "."
            case ".", "(", ")", "+", "|", "^", "$", "{", "}", "[", "]", "\\":
                pattern += "\\\(character)"
            default:
                pattern.append(character)
            }
            index = glob.index(after: index)
        }
        pattern += "$"
        return pattern
    }
}
