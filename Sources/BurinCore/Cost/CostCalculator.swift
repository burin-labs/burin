//
//  CostCalculator.swift
//  BurinCore
//
//  Formatting for costs settled by Harn.
//

import Foundation

public struct CostCalculator {

    /// Format a cost value for display
    public static func formatCost(_ cost: Double) -> String {
        if cost == 0 { return "$0.00" }
        if cost < 0.01 { return String(format: "$%.4f", cost) }
        return String(format: "$%.2f", cost)
    }

    /// Format a token count for display (e.g., "12.5K")
    public static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000.0) }
        if count >= 1000 { return String(format: "%.1fK", Double(count) / 1000.0) }
        return "\(count)"
    }

}
