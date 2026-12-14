import Foundation

extension HarnVMBridge {
    func sendConfiguredSpendingLimits(_ configured: AgentSettings.SpendingLimits, sessionId: String) {
        let limits = configured.normalized
        guard limits.maxCostUsd != nil || limits.maxTokens != nil else { return }
        var params: [String: ACPValue] = ["sessionId": .string(sessionId)]
        if let maxCostUsd = limits.maxCostUsd {
            params["llm_cost_usd"] = .double(maxCostUsd)
        }
        if let maxTokens = limits.maxTokens {
            params["llm_tokens"] = .int(Int(clamping: maxTokens))
        }
        sendNotification(
            method: HarnACPTransportControlMethod.sessionSetBudget.rawValue,
            params: .object(params)
        )
    }
}
