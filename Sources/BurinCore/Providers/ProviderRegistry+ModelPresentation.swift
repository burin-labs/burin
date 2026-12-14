//
//  ProviderRegistry+ModelPresentation.swift
//  BurinCore
//
//  Thin product projection over Harn's schema-v6 catalog presentation data.
//

import Foundation

extension ProviderRegistry {
    public typealias ModelFamily = HarnCatalogModelFamily

    public typealias ModelFamilyDimension = HarnModelFamilyDimension

    public typealias ModelFamilyValue = HarnModelFamilyValue

    public typealias ModelFamilyPreset = HarnModelFamilyPreset

    public struct ModelFamilySelection: Sendable, Equatable {
        public let provider: String
        public let modelID: String
        public let reasoningEffort: String?
    }

    public struct ModelFamilyCell: Sendable, Equatable {
        public let coordinates: [String: String]
        public let selection: ModelFamilySelection?

        public var isEnabled: Bool { selection != nil }
    }

    public struct ResolvedModelFamilyPreset: Sendable, Equatable {
        public let familyID: String
        public let familyLabel: String
        public let id: String
        public let label: String
        public let plainBlurb: String
        public let coordinates: [String: String]
        public let selection: ModelFamilySelection
    }

    public func modelFamilies() -> [ModelFamily] {
        withStorage(\.families)
    }

    public func modelFamily(id: String) -> ModelFamily? {
        withStorage { storage in
            storage.families.first { $0.id == id }
        }
    }

    public func modelFamilySelection(
        familyID: String,
        coordinates: [String: String]
    ) -> ModelFamilySelection? {
        withStorage { storage in
            storage.familySelection(familyID: familyID, coordinates: coordinates)
        }
    }

    public func modelFamilyCells(familyID: String) -> [ModelFamilyCell] {
        withStorage { storage in
            storage.familyCells(familyID: familyID)
        }
    }

    public func modelFamilyPresets() -> [ResolvedModelFamilyPreset] {
        withStorage { storage in
            storage.familyPresets()
        }
    }

}

extension ProviderRegistry.Storage {
    func familyPresets() -> [ProviderRegistry.ResolvedModelFamilyPreset] {
        families.flatMap { family in
            family.presets.compactMap { preset in
                guard let selection = familySelection(
                    familyID: family.id,
                    coordinates: preset.coordinates
                ) else {
                    return nil
                }
                return ProviderRegistry.ResolvedModelFamilyPreset(
                    familyID: family.id,
                    familyLabel: family.label,
                    id: preset.id,
                    label: preset.label,
                    plainBlurb: preset.plainBlurb,
                    coordinates: preset.coordinates,
                    selection: selection
                )
            }
        }
    }

    func familySelection(
        familyID: String,
        coordinates: [String: String]
    ) -> ProviderRegistry.ModelFamilySelection? {
        guard let family = families.first(where: { $0.id == familyID }),
              coordinates.count == family.dimensions.count else {
            return nil
        }

        var modelID = family.modelID
        var reasoningEffort: String?
        for dimension in family.dimensions {
            guard let coordinate = coordinates[dimension.key],
                  let value = dimension.orderedValues.first(where: { $0.value == coordinate }) else {
                return nil
            }
            switch dimension.kind {
            case "model":
                modelID = value.modelID ?? modelID
            case "reasoning_effort":
                reasoningEffort = value.value
            default:
                return nil
            }
        }

        guard let modelID,
              let model = models.first(where: {
                  $0.provider == family.provider && $0.id == modelID
              }) else {
            return nil
        }
        if let reasoningEffort,
           !model.reasoningEffortLevels.contains(reasoningEffort) {
            return nil
        }
        return ProviderRegistry.ModelFamilySelection(
            provider: family.provider,
            modelID: modelID,
            reasoningEffort: reasoningEffort
        )
    }

    func familyCells(familyID: String) -> [ProviderRegistry.ModelFamilyCell] {
        guard let family = families.first(where: { $0.id == familyID }) else {
            return []
        }
        let coordinates = family.dimensions.reduce(into: [[String: String]()]) { partial, dimension in
            partial = partial.flatMap { existing in
                dimension.orderedValues.map { value in
                    existing.merging([dimension.key: value.value]) { _, newValue in newValue }
                }
            }
        }
        return coordinates.map { coordinates in
            ProviderRegistry.ModelFamilyCell(
                coordinates: coordinates,
                selection: familySelection(familyID: familyID, coordinates: coordinates)
            )
        }
    }
}
