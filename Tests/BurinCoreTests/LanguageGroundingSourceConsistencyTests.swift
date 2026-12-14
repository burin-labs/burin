import Foundation
import XCTest

@testable import BurinCore

/// Guards the SINGLE-SOURCE-of-truth invariant for per-language authoring
/// grounding after the SKILL.md/partial DRY unification.
///
/// Every `id` in the bundled Harn language catalog must resolve to EXACTLY ONE
/// grounding source:
///   - a bundled `lib/skills/<id>-scripting/SKILL.md` body (delivered eagerly
///     by `lib/grounding/lang-authoring.harn` for the fingerprinted language),
///     OR
///   - a `partials/lang/<id>.harn.prompt` partial (the secondary edit-example
///     path: `partials/edit-examples-by-language.harn.prompt` ->
///     `lang/_dispatch.harn.prompt`).
///
/// A language must NOT have both (that was the drift this unification removed),
/// and no partial may be orphaned without a catalog entry. `typescript` and
/// `javascript` intentionally share the `typescript-scripting` skill.
final class LanguageGroundingSourceConsistencyTests: XCTestCase {
    /// Catalog ids whose backing SKILL.md stem differs from the catalog id
    /// (`javascript` is served by `typescript-scripting`).
    private static let skillStemForCatalogId: [String: String] = [
        "javascript": "typescript"
    ]

    /// Partial ids that are intentionally not in `language-catalog.json`.
    /// `_fallback` is the dispatch escape hatch; `_dispatch` is the shared
    /// template ladder; `harn` covers Burin's own pipeline-authoring language
    /// (not a user project language); and `harn-quickref` is a bundled quickref
    /// included by `harn.harn.prompt`.
    private static let knownNonCatalogPartials: Set<String> = ["_dispatch", "_fallback", "harn", "harn-quickref"]

    private func catalogLanguageIds() throws -> Set<String> {
        let bundle = BurinCoreResources.bundle
        guard let url = bundle.url(
            forResource: "language-catalog",
            withExtension: "json",
            subdirectory: "pipelines/data"
        ) else {
            XCTFail("language-catalog.json not found in BurinCore bundle")
            return []
        }
        let data = try Data(contentsOf: url)
        let parsed = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        var ids: Set<String> = []
        for entry in parsed {
            if let id = entry["id"] as? String, !id.isEmpty {
                ids.insert(id.lowercased())
            }
        }
        return ids
    }

    private func languagePartialIds() throws -> Set<String> {
        let bundle = BurinCoreResources.bundle
        guard let url = bundle.url(
            forResource: "_fallback",
            withExtension: "harn.prompt",
            subdirectory: "pipelines/partials/lang"
        ) else {
            XCTFail("partials/lang/_fallback.harn.prompt not found — did the directory ship with the bundle?")
            return []
        }
        let dir = url.deletingLastPathComponent()
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        var ids: Set<String> = []
        for name in contents where name.hasSuffix(".harn.prompt") {
            let id = name.replacingOccurrences(of: ".harn.prompt", with: "")
            if Self.knownNonCatalogPartials.contains(id) { continue }
            ids.insert(id.lowercased())
        }
        return ids
    }

    /// True iff a bundled `lib/skills/<stem>-scripting/SKILL.md` exists for the
    /// given catalog id (mapping `javascript` -> `typescript`).
    private func hasBundledSkill(forCatalogId id: String) -> Bool {
        let stem = Self.skillStemForCatalogId[id] ?? id
        let bundle = BurinCoreResources.bundle
        return bundle.url(
            forResource: "SKILL",
            withExtension: "md",
            subdirectory: "pipelines/lib/skills/\(stem)-scripting"
        ) != nil
    }

    /// Every catalog id resolves to exactly one source: a SKILL.md OR a partial.
    func testEveryCatalogLanguageResolvesToExactlyOneSource() throws {
        let catalog = try catalogLanguageIds()
        let partials = try languagePartialIds()
        var unresolved: [String] = []
        var bothSources: [String] = []
        for id in catalog.sorted() {
            let hasSkill = hasBundledSkill(forCatalogId: id)
            let hasPartial = partials.contains(id)
            if !hasSkill && !hasPartial { unresolved.append(id) }
            if hasSkill && hasPartial { bothSources.append(id) }
        }
        XCTAssertTrue(
            unresolved.isEmpty,
            "catalog languages with NO grounding source (neither SKILL.md nor partials/lang/<id>.harn.prompt): \(unresolved)"
        )
        XCTAssertTrue(
            bothSources.isEmpty,
            "catalog languages with TWO grounding sources (both a SKILL.md and a partial — DRY drift reintroduced): \(bothSources)"
        )
    }

    /// No partial is orphaned: every remaining `partials/lang/<id>.harn.prompt`
    /// has a matching catalog id AND is NOT also covered by a SKILL.md.
    func testEveryRemainingPartialIsForACatalogLanguageWithoutASkill() throws {
        let catalog = try catalogLanguageIds()
        let partials = try languagePartialIds()
        let extraneous = partials.subtracting(catalog)
        XCTAssertTrue(
            extraneous.isEmpty,
            "partials/lang/ contains partials with no matching language-catalog.json id: \(extraneous.sorted())"
        )
        let redundant = partials.filter { hasBundledSkill(forCatalogId: $0) }
        XCTAssertTrue(
            redundant.isEmpty,
            "partials/lang/ still contains a partial for a SKILL.md-backed language (should be deleted as a duplicate source): \(redundant.sorted())"
        )
    }
}
