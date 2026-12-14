//
//  DayPlanFixture.swift
//  burin
//
//  Deterministic `DayPlan` fixtures for previews, tests, and the explicit
//  `--debug-day-plan-fixture` path.
//

import Foundation
import BurinCore

enum DayPlanFixture {

    /// Stable date used by the fixture so previews and tests don't churn
    /// the `generatedAt` field on every run. Picked once, never moves.
    static let referenceDate = Date(timeIntervalSince1970: 1_716_672_000)

    /// Three roots, three items, one cross-repo dependency edge. Mirrors
    /// the live composer output shape so panel layout and hand-off tests
    /// can stay deterministic.
    static func threeRoot3Item() -> DayPlan {
        let burinRoot = URL(fileURLWithPath: "/Users/example/projects/burin-code", isDirectory: true)
        let harnRoot = URL(fileURLWithPath: "/Users/example/projects/harn", isDirectory: true)
        let cloudRoot = URL(fileURLWithPath: "/Users/example/projects/edge-proxy", isDirectory: true)

        let harnItem = DayPlanItem(
            id: "harn.tighten-vm-error-paths",
            root: harnRoot,
            fileScope: ["crates/harn-vm/src/error.rs"],
            riskClass: .medium,
            dependencies: [],
            estimatedCostClass: .standard,
            summary: "Tighten VM error attribution so wire failures keep their source span."
        )
        let burinItem = DayPlanItem(
            id: "burin.surface-vm-errors-in-ui",
            root: burinRoot,
            fileScope: ["Sources/BurinCore/Harn/HarnVMBridge.swift"],
            riskClass: .low,
            dependencies: ["harn.tighten-vm-error-paths"],
            estimatedCostClass: .cheap,
            summary: "Surface the new VM error spans in the host conversation transcript."
        )
        let cloudItem = DayPlanItem(
            id: "cloud.replay-fixture-roundtrip",
            root: cloudRoot,
            fileScope: ["services/replay/src/handlers.rs"],
            riskClass: .high,
            dependencies: [],
            estimatedCostClass: .expensive,
            summary: "Land the replay-fixture roundtrip migration behind the staging flag."
        )

        return DayPlan(
            objective: "Land the cross-repo VM error-attribution slice.",
            items: [harnItem, burinItem, cloudItem],
            generatedAt: referenceDate
        )
    }
}
