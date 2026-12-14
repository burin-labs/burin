import Foundation

extension ProviderRegistry.FastMode {

    /// Fast-tier pricing, whether the catalog states it outright or leaves it
    /// to be derived from the standard rate and `costMultiplier`.
    ///
    /// Most rows state only the multiplier, so reading `pricing` directly
    /// reports "no price" for a tier that is priced perfectly well.
    ///
    /// An explicit block wins where a row carries one.
    ///
    /// This is a display projection, not cost math: Harn's `settle_call_cost`
    /// prices every turn. Bands, promotions, schedules, hosted-tool fees and
    /// modality rates are deliberately not carried into a derived fast price
    /// (see `ProviderRegistryTests.catalogPricingFieldDisposition`).
    public func effectivePricing(
        standard: ProviderRegistry.Pricing?
    ) -> ProviderRegistry.Pricing? {
        if let pricing { return pricing }
        guard let standard, let costMultiplier else { return nil }
        return ProviderRegistry.Pricing(
            cacheReadPerMTok: standard.cacheReadPerMTok.map { $0 * costMultiplier },
            cacheWrite1hPerMTok: standard.cacheWrite1hPerMTok.map { $0 * costMultiplier },
            cacheWritePerMTok: standard.cacheWritePerMTok.map { $0 * costMultiplier },
            hostedToolFees: nil,
            inputPerMTok: standard.inputPerMTok * costMultiplier,
            inputTokenBands: nil,
            modalityRates: nil,
            outputPerMTok: standard.outputPerMTok * costMultiplier,
            promotions: nil,
            schedules: nil
        )
    }
}
