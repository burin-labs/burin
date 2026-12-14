//
//  CrystallizationBundleManifest+Review.swift
//  BurinCore
//
//  Review-surface conveniences over the generated Harn bundle manifest
//  (`CrystallizationBundleManifest.generated.swift`). The wire types are
//  generated from the pinned Harn; only Burin-owned derivations live here.
//

import Foundation

public extension CrystallizationBundleManifest {
    /// All steps in declaration order, regardless of segment kind.
    var allSteps: [CrystallizationBundleStep] {
        (deterministicSteps + fuzzySteps).sorted { $0.index < $1.index }
    }

    /// Whether at least one step is fuzzy/LLM-required.
    var hasFuzzySteps: Bool { !fuzzySteps.isEmpty }
}

extension CrystallizationBundleStep: Identifiable {
    public var id: String { "\(segment.rawValue)#\(index)#\(name)" }
}

extension CrystallizationBundleSourceTrace: Identifiable {
    public var id: String { traceId }
}

extension CrystallizationShadowTraceResult: Identifiable {
    public var id: String { traceId }
}

extension CrystallizationBundleFixtureRef: Identifiable {
    public var id: String { traceId }
}
