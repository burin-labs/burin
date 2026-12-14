import Foundation
import BurinCore

struct ModelSelectionRefusal: Equatable {
    let modelID: String
    let successor: String?
    let note: String?

    var code: String { "model_retired" }

    var message: String {
        var lines = [SettingsL10n.Model.retiredModel(modelID)]
        if let successor { lines.append(SettingsL10n.Model.retiredModelSuccessor(successor)) }
        if let note { lines.append(note) }
        return lines.joined(separator: "\n")
    }
}

extension ModelRegistry {
    func retirementRefusal(for model: LLMModel) -> ModelSelectionRefusal? {
        guard let entry = catalogEntry(for: model), entry.isDeprecated else { return nil }
        return ModelSelectionRefusal(
            modelID: entry.id,
            successor: entry.deprecationSupersededBy,
            note: entry.deprecationNote
        )
    }
}
