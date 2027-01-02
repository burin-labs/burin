import Foundation

extension TurnStopNotices {
    /// The one plain sentence naming the ceiling that ended the run. The table
    /// is generated from `spec/turn-stop-notices.json`, whose shared examples the
    /// Rust and Swift tests both assert, so the TUI and the IDE say the same thing.
    public static func budgetCeilingSentence(
        kind: String?,
        maxIterations: Int?,
        limitValue: Double?,
        spentUsd: Double?,
        wallClockMs: Int?
    ) -> String {
        func usd(_ value: Double) -> String { String(format: "$%.2f", value) }
        switch kind.flatMap({ budgetCeilingKinds[$0] }) {
        case "iteration":
            guard let steps = maxIterations, steps > 0 else { return budgetCeilingSentence("unknown") }
            return budgetCeilingSentence("iteration", slots: ["steps": String(steps)])
        case "spend":
            guard let spent = spentUsd else { return budgetCeilingSentence("unknown") }
            guard let limit = limitValue else {
                return budgetCeilingSentence("spend_no_limit", slots: ["spent": usd(spent)])
            }
            return budgetCeilingSentence("spend", slots: ["limit": usd(limit), "spent": usd(spent)])
        case "tokens":
            guard let limit = limitValue else { return budgetCeilingSentence("tokens_no_limit") }
            return budgetCeilingSentence("tokens", slots: ["limit": groupedThousands(limit)])
        case "time":
            guard let elapsed = wallClockMs else { return budgetCeilingSentence("time_no_limit") }
            if elapsed < 90_000 { return budgetCeilingSentence("time_one_minute") }
            return budgetCeilingSentence("time", slots: ["minutes": String((elapsed + 30_000) / 60_000)])
        case "unpriced_call":
            return budgetCeilingSentence("unpriced_call")
        case "verify_failed":
            return budgetCeilingSentence("verify_failed")
        default:
            return budgetCeilingSentence("unknown")
        }
    }

    /// The sentence with the numbers Harn's event brought, if it came.
    static func budgetCeilingSentence(kind: String?, stop: HarnAgentEventBudgetExhausted?) -> String {
        budgetCeilingSentence(
            kind: kind,
            maxIterations: stop?.maxIterations,
            limitValue: stop?.limitValue,
            spentUsd: stop?.sessionCostUsd ?? stop?.costUsd,
            wallClockMs: stop?.wallClockMs
        )
    }

    private static func groupedThousands(_ value: Double) -> String {
        let digits = String(format: "%.0f", value)
        var grouped = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { grouped.append(",") }
            grouped.append(digit)
        }
        return grouped
    }
}
