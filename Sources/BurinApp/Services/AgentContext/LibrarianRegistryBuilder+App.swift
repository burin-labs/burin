//
//  LibrarianRegistryBuilder+App.swift
//  burin
//
//  App-side convenience for building a four-lane LibrarianRegistry. The
//  BurinCore-side `makeCoreRegistry()` registers prompts, hypotheses, and
//  layered_context; this overload layers the App-internal `harn_facts` lane
//  on top.
//

import Foundation
import BurinCore

extension LibrarianRegistryBuilder {
    /// Build a registry preloaded with all four AgentContext lanes:
    /// prompts, hypotheses, layered_context, harn_facts.
    /// BurinApp UI views and view models use this to route their
    /// list-style reads through the unified facade.
    public static func makeAppRegistry() async -> LibrarianRegistry {
        let registry = await makeCoreRegistry()
        await registry.register(HarnProbeFactLane())
        return registry
    }
}
