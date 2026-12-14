//
//  SymbolRelevance.swift
//  BurinCore
//
//  Centralized symbol relevance scoring. Used by:
//    - plan/context builders for symbol index file discovery
//
//  Combines keyword matching with TextSimilarity's sentence-embedding backend
//  when available. Language and project-layout agnostic.
//

import Foundation

public struct ScoredSymbol {
    public let symbol: SymbolRecord
    public let score: Double
    public let matchedKeywords: Set<String>
}

public enum SymbolRelevance {

    /// Score all symbols in a scan result against a task description.
    /// Returns symbols sorted by relevance (highest first), limited to `maxResults`.
    /// Uses semantic similarity (NLEmbedding) when available, falls back to keyword matching.
    public static func rank(
        task: String,
        symbols: [SymbolRecord],
        maxResults: Int = 10,
        deprioritizeTests: Bool = true
    ) -> [ScoredSymbol] {
        let keywords = extractKeywords(from: task)
        guard !keywords.isEmpty || !task.isEmpty else { return [] }

        var scored = scoreWithEmbeddings(task: task, symbols: symbols, keywords: keywords)
        scored.append(contentsOf: scoreWithKeywords(symbols: symbols, keywords: keywords, exclude: scored))

        scored.sort { a, b in
            if deprioritizeTests {
                let aIsTest = isTestPath(a.symbol.filePath)
                let bIsTest = isTestPath(b.symbol.filePath)
                if aIsTest != bIsTest { return !aIsTest }
            }
            return a.score > b.score
        }
        return Array(scored.prefix(maxResults))
    }

    private static func isTestPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasPrefix("tests/")
            || lower.hasPrefix("test/")
            || lower.contains("/tests/")
            || lower.contains("/test/")
            || lower.contains("__tests__")
            || lower.contains(".test.")
            || lower.contains(".spec.")
            || lower.contains("_test.")
            || lower.contains("_spec.")
    }

    /// The embedding pass scores through `TextSimilarity`'s backend, the one
    /// its conformance gate measures. It runs only where the sentence
    /// embedding is available; other hosts rank by keywords alone.
    private static func scoreWithEmbeddings(task: String, symbols: [SymbolRecord], keywords: [String]) -> [ScoredSymbol] {
        guard let scorer = TextSimilarity.scorer(using: .appleSentenceEmbedding) else { return [] }
        var scored: [ScoredSymbol] = []
        for symbol in symbols {
            let symbolWords = splitIdentifier(symbol.name).joined(separator: " ")
            let symbolDesc = "\(symbolWords) \(symbol.filePath)"
            guard let similarity = scorer.cosine(task, symbolDesc), similarity > 0 else { continue }
            // Cosine distance is 1 - similarity; distances under 1 score
            // (1.5 - distance) * 3.
            let semanticScore = (0.5 + similarity) * 3.0
            let matchedKws = keywords.filter { symbol.name.lowercased().contains($0) || symbol.filePath.lowercased().contains($0) }
            scored.append(ScoredSymbol(symbol: symbol, score: semanticScore + Double(matchedKws.count), matchedKeywords: Set(matchedKws)))
        }
        return scored
    }

    private static func scoreWithKeywords(
        symbols: [SymbolRecord], keywords: [String], exclude: [ScoredSymbol]
    ) -> [ScoredSymbol] {
        let existingNames = Set(exclude.map { $0.symbol.name + $0.symbol.filePath })
        var scored: [ScoredSymbol] = []
        for symbol in symbols {
            guard !existingNames.contains(symbol.name + symbol.filePath) else { continue }
            let symbolLower = symbol.name.lowercased()
            let pathLower = symbol.filePath.lowercased()
            var matchedKws: Set<String> = []
            var score: Double = 0
            for kw in keywords {
                if symbolLower.contains(kw) { matchedKws.insert(kw); score += 3.0
                } else if pathLower.contains(kw) { matchedKws.insert(kw); score += 1.0 }
            }
            if score > 0 {
                score += symbol.importanceScore * 0.1
                scored.append(ScoredSymbol(symbol: symbol, score: score, matchedKeywords: matchedKws))
            }
        }
        return scored
    }

    // MARK: - Similarity Helpers

    /// Compute semantic similarity between two strings using NLEmbedding.
    /// Returns a score from 0.0 (unrelated) to 1.0 (identical meaning).
    /// Uses the same cross-platform cosine owner as memory lookup.
    public static func similarity(_ a: String, _ b: String) -> Double {
        TextSimilarity.cosine(a, b)
    }

    /// Split a camelCase or snake_case identifier into individual words.
    /// "subscriptionResponse" → ["subscription", "Response"]
    /// "get_user_by_id" → ["get", "user", "by", "id"]
    public static func splitIdentifier(_ name: String) -> [String] {
        var words: [String] = []
        var current = ""
        for char in name {
            if char == "_" || char == "-" {
                if !current.isEmpty { words.append(current) }
                current = ""
            } else if char.isUppercase && !current.isEmpty && current.last?.isLowercase == true {
                words.append(current)
                current = String(char)
            } else {
                current.append(char)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// Extract keywords from a task description.
    /// Filters stop words, short words, and common coding task verbs.
    public static func extractKeywords(from task: String) -> [String] {
        let stopWords: Set<String> = [
            "the", "and", "for", "with", "from", "that", "this", "into", "should",
            "test", "tests", "write", "create", "add", "fix", "update", "delete",
            "new", "existing", "all", "each", "make", "use", "using", "code",
            "file", "files", "integration", "comprehensive", "refactor", "extract",
            "shared", "handler", "route", "endpoint", "implement", "build",
            "bug", "error", "failing", "broken", "returns", "instead"
        ]
        return Array(Set(
            task.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 3 && !stopWords.contains($0) }
        ))
    }
}
