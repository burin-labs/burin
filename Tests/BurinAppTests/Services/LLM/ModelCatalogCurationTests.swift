import XCTest
@testable import BurinApp
@testable import BurinCore

/// Curation and row naming must come from catalog-owned facts, and must
/// actually shrink what the settings pane offers by default.
@MainActor
final class ModelCatalogCurationTests: XCTestCase {

    // MARK: - Legacy models come from the catalog, not a host list

    func testEveryDeprecatedCatalogRowIsCuratedLegacy() {
        let registry = ProviderRegistry.shared
        let models = registry.llmModels()
        let recommended = ModelCatalogCuration.recommendedKeys(registry: registry)

        var deprecatedCount = 0
        for model in models {
            guard let entry = registry.modelEntry(id: model.id, provider: model.provider.harnName),
                  entry.isDeprecated else { continue }
            deprecatedCount += 1
            XCTAssertEqual(
                ModelCatalogCuration.curation(for: model, recommended: recommended, registry: registry),
                .legacy,
                "\(model.id) is deprecated in the catalog and must curate as legacy"
            )
        }
        XCTAssertGreaterThan(
            deprecatedCount, 0,
            "the bundled catalog must contain deprecated rows for this test to mean anything"
        )
    }

    func testRecommendedSetIsExactlyWhatTheCatalogPointsAt() {
        let registry = ProviderRegistry.shared
        let recommended = ModelCatalogCuration.recommendedKeys(registry: registry)

        XCTAssertFalse(recommended.isEmpty, "the catalog must point at some models")
        for variant in registry.variants() {
            XCTAssertTrue(
                recommended.contains(
                    ModelCatalogKey(provider: variant.provider, modelID: variant.modelID)
                ),
                "variant \(variant.id) target must be recommended"
            )
        }
        for preset in registry.modelFamilyPresets() {
            XCTAssertTrue(
                recommended.contains(
                    ModelCatalogKey(
                        provider: preset.selection.provider,
                        modelID: preset.selection.modelID
                    )
                ),
                "family preset \(preset.label) target must be recommended"
            )
        }
        XCTAssertLessThan(
            recommended.count, registry.llmModels().count / 4,
            "a recommended cluster that is most of the catalog is not a cluster"
        )
    }

    // MARK: - The duplicate-looking rows

    /// Two Claude Sonnet 3.5 snapshots share a display name, which is why the
    /// pane appeared to list the same model twice. Colliding rows fall back to
    /// the catalog `name`, which carries the snapshot date.
    func testCollidingDisplayNamesFallBackToTheDistinguishingName() throws {
        let models = ProviderRegistry.shared.llmModels()
        let labels = ModelCatalogCuration.disambiguatedLabels(for: models)

        var seen: [String: [String]] = [:]
        for model in models {
            let label = try XCTUnwrap(labels[ModelCatalogKey(model)])
            seen["\(model.provider.harnName)\u{1F}\(label)", default: []].append(model.id)
        }
        let collisions = seen.filter { $0.value.count > 1 }
        XCTAssertTrue(
            collisions.isEmpty,
            "no two rows from one provider may render the same label: \(collisions)"
        )
    }

    func testSonnet35SnapshotsAreDistinguishableAndLegacy() throws {
        let registry = ProviderRegistry.shared
        let models = registry.llmModels()
        let snapshots = models.filter {
            $0.provider == .anthropic && $0.id.hasPrefix("claude-3-5-sonnet-")
        }
        try XCTSkipIf(snapshots.count < 2, "catalog no longer ships two Sonnet 3.5 snapshots")

        let labels = ModelCatalogCuration.disambiguatedLabels(for: models)
        let recommended = ModelCatalogCuration.recommendedKeys(registry: registry)
        let rendered = Set(snapshots.compactMap { labels[ModelCatalogKey($0)] })
        XCTAssertEqual(
            rendered.count, snapshots.count,
            "each Sonnet 3.5 snapshot must render a distinct label, got \(rendered)"
        )
        for model in snapshots {
            XCTAssertEqual(
                ModelCatalogCuration.curation(for: model, recommended: recommended, registry: registry),
                .legacy,
                "\(model.id) is retired and belongs in the legacy drawer"
            )
            XCTAssertNotNil(
                ModelCatalogCuration.supersededByLabel(for: model, registry: registry),
                "\(model.id) must tell the user what replaced it"
            )
        }
    }

    // MARK: - What the pane offers by default

    /// The complaint was near-infinite scroll. Assert the default (non-legacy)
    /// browse set is materially smaller than the raw catalog.
    func testLegacyRowsAreFoldedOutOfTheDefaultBrowseSet() {
        let rows = ModelPickerBrowseBuilder.rows(
            from: ProviderRegistry.shared.llmModels(),
            isDirectlyConfigured: { _ in false }
        )
        let legacy = rows.filter { $0.curation == .legacy }
        let defaultSet = rows.filter { $0.curation != .legacy }

        XCTAssertFalse(legacy.isEmpty, "there must be legacy rows to fold away")
        XCTAssertEqual(legacy.count + defaultSet.count, rows.count)
        XCTAssertTrue(
            rows.first?.curation == .recommended,
            "recommended rows must sort ahead of everything else"
        )
        // Not every retired row declares a successor (6 of 27 in the bundled
        // catalog do not), so the invariant is that we surface the pointer
        // exactly when the catalog has one — never that one always exists.
        let registry = ProviderRegistry.shared
        for row in legacy {
            let declared = registry
                .modelEntry(id: row.model.id, provider: row.model.provider.harnName)?
                .deprecationSupersededBy
            if let declared, !declared.isEmpty {
                XCTAssertNotNil(
                    row.supersededBy,
                    "\(row.model.id) declares a successor and must show it"
                )
            } else {
                XCTAssertNil(
                    row.supersededBy,
                    "\(row.model.id) declares no successor, so we must not invent one"
                )
            }
        }
        XCTAssertTrue(
            legacy.contains { $0.supersededBy != nil },
            "the catalog must declare at least one successor for this to be meaningful"
        )
        XCTAssertTrue(
            defaultSet.allSatisfy { $0.supersededBy == nil },
            "only retired rows carry a replacement pointer"
        )
    }

    func testEveryRowCarriesReadinessTruthRatherThanASupplyLabel() {
        let rows = ModelPickerBrowseBuilder.rows(
            from: ProviderRegistry.shared.llmModels(),
            isDirectlyConfigured: { $0 == .anthropic }
        )
        let anthropic = rows.filter { $0.model.provider == .anthropic }
        let unconfigured = rows.filter { $0.model.provider == .openai }

        XCTAssertFalse(anthropic.isEmpty)
        XCTAssertFalse(unconfigured.isEmpty)
        XCTAssertTrue(anthropic.allSatisfy { $0.availability == .configuredHosted })
        XCTAssertTrue(anthropic.allSatisfy { $0.badgeSaysKeySaved })
        XCTAssertTrue(anthropic.allSatisfy { $0.requirement == nil })
        XCTAssertTrue(
            unconfigured.allSatisfy { $0.requirement?.contains("OpenAI") == true },
            "an unusable row must name the provider whose key is missing"
        )
        XCTAssertTrue(
            unconfigured.allSatisfy { !$0.isReady },
            "rows with no key must not claim readiness"
        )
    }

    /// The settings pane embeds the picker without passing credential state.
    /// While the parameter defaulted to `{ _ in true }` every row in that pane
    /// claimed a saved key, which is the chip ambiguity the overhaul set out to
    /// remove. A caller that knows nothing must contribute nothing.
    func testAbsentCredentialKnowledgeNeverManufacturesReadiness() {
        let models = ProviderRegistry.shared.llmModels()
        let uninformed = ModelPickerBrowseBuilder.rows(
            from: models,
            isDirectlyConfigured: { _ in false }
        )
        let asserted = ModelPickerBrowseBuilder.rows(
            from: models,
            isDirectlyConfigured: { _ in true }
        )

        XCTAssertTrue(
            asserted.allSatisfy(\.isReady),
            "claiming every provider is configured should mark every row ready"
        )
        XCTAssertTrue(
            uninformed.contains { !$0.isReady },
            "with no credential knowledge some rows must still read as needing a key"
        )
        XCTAssertNotEqual(
            uninformed.filter(\.isReady).count,
            asserted.count,
            "the uninformed default must not be equivalent to asserting configured"
        )
    }
}

private extension ModelPickerBrowseRow {
    var badgeSaysKeySaved: Bool { availability.badgeLabel == "key saved" }
}
