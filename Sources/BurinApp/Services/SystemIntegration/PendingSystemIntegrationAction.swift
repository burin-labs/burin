import Foundation

struct PendingSystemIntegrationAction {
    let action: SystemIntegrationAction
    private(set) var generation: UUID

    func belongs(to projectRoot: String?) -> Bool {
        action.requestedProjectPath == projectRoot.map { ($0 as NSString).standardizingPath }
    }

    func preservesFirstPrompt(against action: SystemIntegrationAction, generation: UUID) -> Bool {
        guard isCurrent(generation: generation), belongs(to: action.requestedProjectPath) else { return false }
        if case .runAgentTask = self.action { return true }
        return false
    }

    func isCurrent(generation: UUID) -> Bool {
        self.generation == generation
    }

    mutating func carryAcrossBinding(from oldGeneration: UUID, to newGeneration: UUID) {
        guard generation == oldGeneration else { return }
        generation = newGeneration
    }
}
