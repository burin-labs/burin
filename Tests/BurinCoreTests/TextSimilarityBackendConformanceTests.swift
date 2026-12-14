// Binds every backend's ranksByMeaning claim to retrieval on real Burin files.

import Foundation
import XCTest
@testable import BurinCore

final class TextSimilarityBackendConformanceTests: XCTestCase {
    private struct Query: Decodable {
        let query: String
        let gold: String
    }

    private struct Document {
        let path: String
        let text: String
    }

    private struct Result {
        let hits: Int
        let trace: [String]
    }

    private static func corpus() throws -> ([Query], [Document]) {
        let testDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let root = testDirectory.deletingLastPathComponent().deletingLastPathComponent()
        let fixture = testDirectory.appendingPathComponent("Fixtures/meaning-retrieval-corpus.json")
        let queries = try JSONDecoder().decode([Query].self, from: Data(contentsOf: fixture))
        _ = try XCTUnwrap(queries.count >= 10 ? queries : nil, "Retrieval corpus must not shrink below ten queries")
        _ = try XCTUnwrap(Set(queries.map(\.gold)).count == queries.count ? queries : nil,
                          "Each query needs a distinct gold file")
        let documents = try queries.map { item -> Document in
            XCTAssertTrue(item.gold.hasPrefix("Sources/BurinCore/") && !item.gold.contains(".."))
            let source = try String(contentsOf: root.appendingPathComponent(item.gold), encoding: .utf8)
            return Document(path: item.gold, text: item.gold + "\n" + String(source.prefix(1_200)))
        }
        return (queries, documents)
    }

    private static func measure(
        _ backend: TextSimilarity.Backend,
        queries: [Query],
        documents: [Document]
    ) -> Result? {
        var hits = 0
        var trace: [String] = []
        for item in queries {
            let scored = documents.compactMap { document -> (String, Double)? in
                guard let score = TextSimilarity.cosine(item.query, document.text, using: backend) else {
                    return nil
                }
                return (document.path, score)
            }
            guard scored.count == documents.count else { return nil }
            let goldScore = scored.first { $0.0 == item.gold }!.1
            let bestDecoy = scored.filter { $0.0 != item.gold }.map { $0.1 }.max()!
            if goldScore > bestDecoy { hits += 1 }
            trace.append("\(item.gold): gold \(goldScore), best decoy \(bestDecoy)")
        }
        return Result(hits: hits, trace: trace)
    }

    /// A false claim on the lexical floor must fail the first, beats-lexical
    /// assertion, even if the corpus or quality threshold changes later.
    func testBackendMeaningClaimsMatchMeasuredRetrieval() throws {
        let (queries, documents) = try Self.corpus()
        let floor = try XCTUnwrap(Self.measure(.termFrequencyFloor, queries: queries, documents: documents))
        let minimumHits = (queries.count * 3 + 4) / 5 // At least 60%, rounded up.
        for backend in [TextSimilarity.Backend.termFrequencyFloor, .appleSentenceEmbedding] {
            guard let result = Self.measure(backend, queries: queries, documents: documents) else {
                XCTAssertFalse(backend.ranksByMeaning, "\(backend.rawValue) claims meaning but is unavailable")
                continue
            }
            let evidence = "\(backend.rawValue): \(result.hits)/\(queries.count) exact top-1; "
                + "lexical floor \(floor.hits)/\(queries.count)\n"
                + result.trace.joined(separator: "\n")
            if backend.ranksByMeaning {
                XCTAssertGreaterThan(result.hits, floor.hits,
                                     "Claiming backend must beat lexical floor on the same corpus. \(evidence)")
                XCTAssertGreaterThanOrEqual(result.hits, minimumHits,
                                            "Claiming backend misses the retrieval bar. \(evidence)")
            } else {
                XCTAssertFalse(result.hits > floor.hits && result.hits >= minimumHits,
                               "Disclaiming backend now passes the retrieval bar. \(evidence)")
            }
        }
    }

    /// The gate above measures `TextSimilarity`'s backends. That only binds
    /// the product if no other code holds its own embedding model: a second
    /// `NaturalLanguage` importer could rank results the gate never scored.
    func testTextSimilarityIsTheOnlyNaturalLanguageImporter() throws {
        let testDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let sources = testDirectory.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var importers: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            let imports = source.split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces) == "import NaturalLanguage"
            }
            if imports { importers.append(file.path.replacingOccurrences(of: sources.path + "/", with: "")) }
        }
        XCTAssertEqual(importers.sorted(), ["BurinCore/AgentContext/TextSimilarity.swift"])
    }

    /// The symbol ranker's semantic pass is the measured sentence-embedding
    /// backend, scored as `(0.5 + similarity) * 3` plus matched keywords.
    func testSymbolRankerScoresThroughTheMeasuredBackend() throws {
        guard let scorer = TextSimilarity.scorer(using: .appleSentenceEmbedding) else {
            throw XCTSkip("Sentence embedding unavailable on this host")
        }
        let task = "rank symbols by relevance to the task"
        let symbol = SymbolRecord(
            id: "1", name: "rankSymbols", kind: .function,
            filePath: "Sources/BurinCore/Agent/SymbolRelevance.swift", line: 1
        )
        let ranked = try XCTUnwrap(SymbolRelevance.rank(task: task, symbols: [symbol]).first)
        let similarity = try XCTUnwrap(scorer.cosine(task, "rank Symbols \(symbol.filePath)"))
        let expected = (0.5 + similarity) * 3.0 + Double(ranked.matchedKeywords.count)
        XCTAssertEqual(ranked.score, expected, accuracy: 1e-9)
    }

    func testIdenticalTextScoresOneOnAnyAvailableBackend() {
        let text = "rankSymbols in Sources/Agent/SymbolRelevance.swift"
        for backend in [TextSimilarity.Backend.termFrequencyFloor, .appleSentenceEmbedding] {
            if let score = TextSimilarity.cosine(text, text, using: backend) {
                XCTAssertEqual(score, 1.0, accuracy: 0.001)
            }
        }
    }

    func testEmptyInputScoresZero() {
        XCTAssertEqual(TextSimilarity.cosine("", "anything"), 0.0, accuracy: 0.0001)
        XCTAssertEqual(TextSimilarity.cosine("   ", "anything"), 0.0, accuracy: 0.0001)
    }

    func testScoresStayInUnitRange() throws {
        let (queries, documents) = try Self.corpus()
        for backend in [TextSimilarity.Backend.termFrequencyFloor, .appleSentenceEmbedding] {
            for item in queries {
                for document in documents {
                    guard let score = TextSimilarity.cosine(item.query, document.text, using: backend) else {
                        continue
                    }
                    XCTAssertGreaterThanOrEqual(score, 0.0)
                    XCTAssertLessThanOrEqual(score, 1.0)
                }
            }
        }
    }
}
