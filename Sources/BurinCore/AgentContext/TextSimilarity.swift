//
//  TextSimilarity.swift
//  BurinCore
//
//  One cross-platform cosine scorer for context and memory lookup.
//

import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

public enum TextSimilarity {
    /// Which scorer answered, and whether it has been shown to rank code by
    /// meaning.
    ///
    /// `ranksByMeaning` is earned, not assumed. A backend may only set it
    /// after passing the retrieval bar in
    /// `TextSimilarityBackendConformanceTests`, because being a real
    /// embedding model is not sufficient: measured on this repository's
    /// symbol descriptions, Apple's sentence embedding scores semantically
    /// *unrelated* code sentences at mean cosine 0.42 and genuinely related
    /// query/symbol pairs at mean 0.38. The space is dominated by a
    /// "code-shaped English sentence" direction, so the ordering carries no
    /// retrieval signal. See docs/design/semantic-retrieval.md.
    ///
    /// No backend currently available to Burin ranks code by meaning. Product
    /// copy and tool descriptions must not say otherwise while that holds.
    public enum Backend: String, Sendable {
        /// Apple's on-device sentence embedding, via `NLEmbedding`.
        /// A real model, but not a usable code retriever — see above.
        case appleSentenceEmbedding
        /// Deterministic term-frequency cosine. Shared-term overlap only.
        case termFrequencyFloor

        /// Whether this backend has passed the meaning-retrieval bar.
        public var ranksByMeaning: Bool {
            switch self {
            case .appleSentenceEmbedding, .termFrequencyFloor:
                return false
            }
        }
    }

    /// The scorer `cosine` will use on this platform and OS build.
    ///
    /// `NLEmbedding` can be absent at runtime even where it compiles, so this
    /// probes rather than assuming the availability of the framework.
    public static var activeBackend: Backend {
        #if canImport(NaturalLanguage)
        if NLEmbedding.sentenceEmbedding(for: .english) != nil {
            return .appleSentenceEmbedding
        }
        #endif
        return .termFrequencyFloor
    }

    /// Return cosine similarity in the closed range 0...1.
    /// Apple platforms use the system sentence embedding. Other platforms use
    /// a deterministic term-frequency vector, so lookup stays local and useful
    /// without a model key or network call. Read `activeBackend` before
    /// describing a result as semantic.
    public static func cosine(_ lhs: String, _ rhs: String) -> Double {
        cosine(lhs, rhs, using: activeBackend)
            ?? cosine(lhs, rhs, using: .termFrequencyFloor)
            ?? 0
    }

    /// Score through a named backend so its meaning claim can be compared
    /// with the lexical floor on every platform where it is available.
    /// `nil` means the named backend is unavailable, never a measured zero.
    static func cosine(_ lhs: String, _ rhs: String, using backend: Backend) -> Double? {
        scorer(using: backend)?.cosine(lhs, rhs)
    }

    /// Load `backend` once for a batch of comparisons, or `nil` when it is
    /// unavailable on this host. Every product ranker scores through this, so
    /// the backend `TextSimilarityBackendConformanceTests` measures is the one
    /// that orders results; no caller holds its own embedding model.
    public static func scorer(using backend: Backend) -> Scorer? {
        switch backend {
        case .appleSentenceEmbedding:
            #if canImport(NaturalLanguage)
            guard let embedding = NLEmbedding.sentenceEmbedding(for: .english) else { return nil }
            return Scorer(backend: backend, embedding: embedding)
            #else
            return nil
            #endif
        case .termFrequencyFloor:
            return Scorer(backend: backend)
        }
    }

    /// One loaded backend. `cosine` returns a similarity in 0...1, or `nil`
    /// when the model produced no finite distance for this pair.
    public struct Scorer {
        public let backend: Backend
        #if canImport(NaturalLanguage)
        private let embedding: NLEmbedding?

        fileprivate init(backend: Backend, embedding: NLEmbedding? = nil) {
            self.backend = backend
            self.embedding = embedding
        }
        #else
        fileprivate init(backend: Backend) {
            self.backend = backend
        }
        #endif

        public func cosine(_ lhs: String, _ rhs: String) -> Double? {
            let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
            let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !left.isEmpty, !right.isEmpty else { return 0 }

            switch backend {
            case .appleSentenceEmbedding:
                #if canImport(NaturalLanguage)
                guard let embedding else { return nil }
                let distance = embedding.distance(
                    between: left.lowercased(),
                    and: right.lowercased(),
                    distanceType: .cosine
                )
                return distance.isFinite ? min(1, max(0, 1 - distance)) : nil
                #else
                return nil
                #endif

            case .termFrequencyFloor:
                let leftVector = TextSimilarity.termFrequency(left)
                let rightVector = TextSimilarity.termFrequency(right)
                guard !leftVector.isEmpty, !rightVector.isEmpty else { return 0 }
                let dot = leftVector.reduce(0.0) { partial, item in
                    partial + item.value * (rightVector[item.key] ?? 0)
                }
                let leftNorm = sqrt(leftVector.values.reduce(0.0) { $0 + $1 * $1 })
                let rightNorm = sqrt(rightVector.values.reduce(0.0) { $0 + $1 * $1 })
                guard leftNorm > 0, rightNorm > 0 else { return 0 }
                return min(1, max(0, dot / (leftNorm * rightNorm)))
            }
        }
    }

    fileprivate static func termFrequency(_ text: String) -> [String: Double] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
            .reduce(into: [:]) { counts, token in counts[token, default: 0] += 1 }
    }
}
