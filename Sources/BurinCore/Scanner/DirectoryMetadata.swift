//
//  DirectoryMetadata.swift
//  BurinCore
//
//  Schema-free, namespace-based per-directory metadata for the coding agent.
//
//  Storage: `[String: [String: MetadataValue]]` — namespaces → keys → values.
//  New fields can be added from Harn pipelines without touching Swift code.
//  Typed computed properties (DirectoryMetadata+TypedAccessors.swift) provide
//  backward-compatible access to well-known fields.
//
//  Hierarchical inheritance: child directories inherit parent metadata.
//  Compaction: child entries that match parent are pruned automatically.
//
//  Two-tier staleness tracking:
//    structureHash — file list + sizes (detects added/removed files, free to compute)
//    contentHash   — file content digest (detects code changes, more expensive)
//  Most edits don't change structure, so Tier 2 (LLM) re-enrichment rarely triggers.
//

import Foundation

/// Per-directory metadata used across the agent pipeline.
/// All data lives in namespaced key-value stores. Nil namespace values
/// mean "inherit from parent directory."
public struct DirectoryMetadata: Codable, Sendable, Equatable {

    /// Schema-free namespaced data. Each namespace groups related metadata.
    /// Standard namespaces are defined in MetadataNamespace; Harn pipelines
    /// can define additional namespaces freely.
    public var namespaces: [String: [String: MetadataValue]]

    // Staleness tracking (top-level — metadata about the metadata, not inheritable)
    public var enrichedAt: Date?
    /// Hash of the file list in this directory. Changes when files are added,
    /// removed, or renamed.
    public var structureHash: String?
    /// Hash of file contents. Changes when code is modified.
    /// Tier 2 (LLM) re-enrichment triggers when this changes.
    public var contentHash: String?

    public init() {
        self.namespaces = [:]
    }

    // MARK: - Generic accessors

    /// Get a value from a namespace.
    public func get(_ namespace: String, _ key: String) -> MetadataValue? {
        namespaces[namespace]?[key]
    }

    /// Set a value in a namespace.
    public mutating func set(_ namespace: String, _ key: String, _ value: MetadataValue) {
        if value == .null {
            namespaces[namespace]?.removeValue(forKey: key)
            if namespaces[namespace]?.isEmpty == true {
                namespaces.removeValue(forKey: namespace)
            }
            return
        }
        namespaces[namespace, default: [:]][key] = value
    }

    /// Get an entire namespace as a dict.
    public func namespace(_ name: String) -> [String: MetadataValue]? {
        namespaces[name]
    }

    /// Merge an entire dict into a namespace.
    public mutating func setNamespace(_ name: String, _ dict: [String: MetadataValue]) {
        for (k, v) in dict {
            set(name, k, v)
        }
    }

    // MARK: - Merge & Compact (generic — works for any namespace/key)

    /// True when no data is stored.
    public var isEmpty: Bool {
        namespaces.values.allSatisfy { $0.isEmpty }
            && enrichedAt == nil && structureHash == nil && contentHash == nil
    }

    /// Override non-nil fields from `other` into self.
    public mutating func merge(from other: DirectoryMetadata) {
        for (ns, fields) in other.namespaces {
            for (key, value) in fields {
                namespaces[ns, default: [:]][key] = value
            }
        }
        if let v = other.enrichedAt { enrichedAt = v }
        if let v = other.structureHash { structureHash = v }
        if let v = other.contentHash { contentHash = v }
    }

    /// Nil out fields that match `parent` (for hierarchical compaction).
    /// isPackageRoot and availableHelpers are never compacted (directory-specific).
    public mutating func removeMatching(_ parent: DirectoryMetadata) {
        // Keys that should never be compacted (directory-specific by nature)
        let neverCompact: Set<String> = [
            "\(MetadataNamespace.classification)/isPackageRoot",
            "\(MetadataNamespace.codebase)/helpers",
            "\(MetadataNamespace.types)/definedTypes",
            "\(MetadataNamespace.types)/publicSignatures"
        ]

        for (ns, fields) in namespaces {
            for (key, value) in fields {
                let fullKey = "\(ns)/\(key)"
                if neverCompact.contains(fullKey) { continue }
                if parent.namespaces[ns]?[key] == value {
                    namespaces[ns]?.removeValue(forKey: key)
                }
            }
            if namespaces[ns]?.isEmpty == true {
                namespaces.removeValue(forKey: ns)
            }
        }
        if enrichedAt == parent.enrichedAt { enrichedAt = nil }
        if structureHash == parent.structureHash { structureHash = nil }
        if contentHash == parent.contentHash { contentHash = nil }
    }
}
