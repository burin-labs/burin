//
//  LibrarianRegistryBuilder.swift
//  BurinCore
//
//  Convenience for building a LibrarianRegistry from the BurinCore-side lanes.
//  BurinApp callers register the harn_facts lane on top of this base.
//

import Foundation

public enum LibrarianRegistryBuilder {
    /// Build a registry preloaded with the three BurinCore-side lanes:
    /// prompts, hypotheses, layered_context. Call sites in BurinApp augment
    /// this with the App-side harn_facts lane. Memories are not a lane: the
    /// `knowledge/memory` pipeline owns them (`ProjectMemoryClient`).
    public static func makeCoreRegistry() async -> LibrarianRegistry {
        let registry = LibrarianRegistry()
        await registry.register(PromptLibrarianLane())
        await registry.register(HumanHypothesisLane())
        await registry.register(LayeredContextLane())
        return registry
    }
}
