//
//  HostCallbackRegistry.swift
//  BurinCore
//
//  Registry for host callbacks accessible from Harn pipelines via `host_call`.
//  Callbacks are registered by the host (IDE or headless bridge) and invoked by the
//  Rust VM through the JSON-RPC bridge.
//

import Foundation

/// Async callback that receives a dict of HarnValues and returns a HarnValue.
public typealias HostCallbackFn = ([String: HarnValue]) async throws -> HarnValue

/// Registry of named host callbacks for Harn's `host_call` builtin.
public class HostCallbackRegistry {
    private var callbacks: [String: HostCallbackFn] = [:]

    public init() {}

    public func register(_ name: String, _ fn: @escaping HostCallbackFn) {
        callbacks[name] = fn
    }

    public func get(_ name: String) -> HostCallbackFn? {
        callbacks[name]
    }

    public var registeredNames: [String] {
        callbacks.keys.sorted()
    }
}
