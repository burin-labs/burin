//
//  ProviderRegistry+CatalogMetadata.swift
//  BurinCore
//

import Foundation
import TOMLDecoder

extension ProviderRegistry {
    /// A provider's declared data-handling posture, as published by that
    /// provider and recorded in the Harn catalog.
    ///
    /// Burin surfaces this verbatim and never rewords it. The wording of a
    /// privacy claim is the claim, and the `sources` are what let a person
    /// check it for themselves rather than take Burin's word for it.
    public typealias DataHandling = HarnProviderDataControls

    public typealias RateLimits = HarnRateLimits

    // Custom TOML overlays accept fractional milliseconds; the generated
    // catalog stores whole milliseconds, so this projection keeps that precision.
    public struct ServingPerformance: Sendable, Equatable {
        public let observedTTFTMs: Double?
        public let outputTokensPerSec: Double?
        public let timeToAnswerS: Double?
        public let source: String?
        public let sourceURL: String?
        public let lastVerified: String?
        public let sampleSize: Int?
        public let notes: String?
    }

    static func servingPerformance(from performance: HarnServingPerformance) -> ServingPerformance {
        ServingPerformance(
            observedTTFTMs: performance.observedTtftMs.map(Double.init),
            outputTokensPerSec: performance.outputTokensPerSec,
            timeToAnswerS: performance.timeToAnswerS,
            source: performance.source,
            sourceURL: performance.sourceURL,
            lastVerified: performance.lastVerified,
            sampleSize: performance.sampleSize,
            notes: performance.notes
        )
    }

    static func parseRateLimits(_ table: TOMLTable) -> RateLimits? {
        guard table.contains(key: "rate_limits"),
              let limitsTable = try? table.table(forKey: "rate_limits") else {
            return nil
        }
        return RateLimits(
            concurrency: integerOrNil(limitsTable, key: "concurrency"),
            inputTpm: integerOrNil(limitsTable, key: "input_tpm"),
            lastVerified: stringOrNil(limitsTable, key: "last_verified"),
            notes: stringOrNil(limitsTable, key: "notes"),
            outputTpm: integerOrNil(limitsTable, key: "output_tpm"),
            rpd: integerOrNil(limitsTable, key: "rpd"),
            rph: integerOrNil(limitsTable, key: "rph"),
            rpm: integerOrNil(limitsTable, key: "rpm"),
            sourceURL: stringOrNil(limitsTable, key: "source_url"),
            tier: stringOrNil(limitsTable, key: "tier"),
            tpd: integerOrNil(limitsTable, key: "tpd"),
            tph: integerOrNil(limitsTable, key: "tph"),
            tpm: integerOrNil(limitsTable, key: "tpm")
        )
    }

    static func parseServingPerformance(_ table: TOMLTable) -> ServingPerformance? {
        guard table.contains(key: "performance"),
              let perfTable = try? table.table(forKey: "performance") else {
            return nil
        }
        return ServingPerformance(
            observedTTFTMs: doubleOrNil(perfTable, key: "observed_ttft_ms"),
            outputTokensPerSec: doubleOrNil(perfTable, key: "output_tokens_per_sec"),
            timeToAnswerS: doubleOrNil(perfTable, key: "time_to_answer_s"),
            source: stringOrNil(perfTable, key: "source"),
            sourceURL: stringOrNil(perfTable, key: "source_url"),
            lastVerified: stringOrNil(perfTable, key: "last_verified"),
            sampleSize: integerOrNil(perfTable, key: "sample_size"),
            notes: stringOrNil(perfTable, key: "notes")
        )
    }
}

public extension HarnProviderDataControls {
    var trainsOnAPITraffic: Bool { trainingDefault == "trains" }
}

public extension HarnRateLimits {
    var inputTPM: Int? { inputTpm }
    var outputTPM: Int? { outputTpm }
}
