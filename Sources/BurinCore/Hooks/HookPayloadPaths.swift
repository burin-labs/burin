//
//  HookPayloadPaths.swift
//  BurinCore
//
//  Canonical key list and shared candidate-path extraction for hook payloads.
//  Hook engines, runtime dispatch, and declarative reminder rules all need to
//  pull file paths from the same payload shape; centralizing the keys avoids
//  the drift that comes from copying the literal in four places.
//

import Foundation

public enum HookPayloadPaths {
    /// Keys that may carry a file path at either the top level of a hook
    /// payload or nested under `tool_input` / `tool_args`. Mirrors the
    /// settings-backed hook schema documented in `HooksEngine`.
    public static let pathKeys: [String] = ["path", "file_path", "source_path", "file", "folder"]

    /// Keys that may nest a tool-input dict carrying additional candidate
    /// paths. Mirrors the keys the declarative reminder rules look at, and
    /// the subset HooksEngine examines (`tool_input` only).
    public static let nestedToolInputKeys: [String] = ["tool_input", "tool_args", "tool", "arguments"]

    /// Collect candidate file paths from a hook payload dict in deterministic
    /// order: explicit `paths` array first, then top-level path keys, then
    /// nested `tool_input` path keys. Empty strings are filtered. Order is
    /// stable across call sites; dedupe/sort policies stay with the caller.
    public static func candidates(
        from payload: [String: Any],
        nestedKeys: [String] = nestedToolInputKeys
    ) -> [String] {
        var collected: [String] = []
        if let paths = payload["paths"] as? [String] {
            collected.append(contentsOf: paths.filter { !$0.isEmpty })
        }
        for key in pathKeys {
            if let value = payload[key] as? String, !value.isEmpty {
                collected.append(value)
            }
        }
        for nestedKey in nestedKeys {
            guard let nested = payload[nestedKey] as? [String: Any] else { continue }
            for key in pathKeys {
                if let value = nested[key] as? String, !value.isEmpty {
                    collected.append(value)
                }
            }
        }
        return collected
    }

    /// Convenience overload for the string-only context dict the IDE entry
    /// path passes when it only ever holds top-level string values.
    public static func candidates(from context: [String: String]) -> [String] {
        pathKeys.compactMap { context[$0] }.filter { !$0.isEmpty }
    }
}
