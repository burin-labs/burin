//
//  ProviderRegistry+TOMLParsing.swift
//  BurinCore
//
//  TOML provider/model overlay parsing, extracted from ProviderRegistry.swift
//  to keep that file within the SwiftLint file_length limit. Behavior-preserving.
//

import Foundation
import TOMLDecoder

// MARK: - Parse provider overlays via TOMLTable
//
// TOMLDecoder's Codable path has a bug when nested Codable types force-cast
// the coding path to its internal TOMLKey type, so decoding into
// `struct Doc: Decodable { let providers: [String: Provider] }` crashes.
// Walking the TOMLTable structural API directly avoids that code path entirely
// and is strictly simpler for this schema.

extension ProviderRegistry {

    static func parse(toml: String) -> Storage {
        do {
            let root = try TOMLTable(source: toml)
            let providers = parseProviders(root: root)
            let aliases = parseAliases(root: root)
            let models = parseModels(root: root)
            let qcDefaults = parseQCDefaults(root: root)
            return Storage(
                providers: providers,
                aliases: aliases,
                variants: [],
                models: models,
                families: [],
                qcDefaults: qcDefaults
            )
        } catch {
            return Storage(
                providers: [],
                aliases: [],
                variants: [],
                models: [],
                families: [],
                qcDefaults: [:]
            )
        }
    }

    private static func parseQCDefaults(root: TOMLTable) -> [String: String] {
        guard root.contains(key: "qc_defaults"),
              let table = try? root.table(forKey: "qc_defaults") else {
            return [:]
        }
        var result: [String: String] = [:]
        for key in table.keys {
            if let value = try? table.string(forKey: key) {
                result[key.lowercased()] = value
            }
        }
        return result
    }

    private static func parsePricing(_ modelTable: TOMLTable) -> Pricing? {
        guard modelTable.contains(key: "pricing"),
              let pricingTable = try? modelTable.table(forKey: "pricing"),
              let input = doubleOrNil(pricingTable, key: "input_per_mtok"),
              let output = doubleOrNil(pricingTable, key: "output_per_mtok") else {
            return nil
        }
        return Pricing(
            inputPerMTok: input,
            outputPerMTok: output,
            cacheReadPerMTok: doubleOrNil(pricingTable, key: "cache_read_per_mtok"),
            cacheWritePerMTok: doubleOrNil(pricingTable, key: "cache_write_per_mtok")
        )
    }

    private static func parseProviders(root: TOMLTable) -> [Provider] {
        guard root.contains(key: "providers"),
              let providersTable = try? root.table(forKey: "providers") else {
            return []
        }
        var providers: [Provider] = []
        for name in providersTable.keys {
            guard let providerTable = try? providersTable.table(forKey: name) else { continue }
            providers.append(
                Provider(
                    name: name,
                    displayName: stringOrNil(providerTable, key: "display_name") ?? name,
                    icon: stringOrNil(providerTable, key: "icon"),
                    classification: stringOrNil(providerTable, key: "classification")
                        ?? (stringOrNil(providerTable, key: "auth_style") == "none" ? "local" : "hosted"),
                    baseURL: stringOrNil(providerTable, key: "base_url"),
                    baseURLEnvKey: stringOrNil(providerTable, key: "base_url_env"),
                    regionEnvKey: stringOrNil(providerTable, key: "region_env"),
                    regions: parseEndpointRegions(providerTable),
                    authStyle: stringOrNil(providerTable, key: "auth_style"),
                    authHeader: stringOrNil(providerTable, key: "auth_header"),
                    authRequired: stringOrNil(providerTable, key: "auth_style") != "none"
                        && stringOrNil(providerTable, key: "auth_style") != nil,
                    authEnvKeys: stringOrStringArray(providerTable, key: "auth_env"),
                    credentialEnvKeys: stringOrStringArray(providerTable, key: "credential_env"),
                    extraHeaders: stringDictOrEmpty(providerTable, key: "extra_headers"),
                    healthcheck: parseHealthcheck(providerTable),
                    rateLimits: parseRateLimits(providerTable),
                    performance: parseServingPerformance(providerTable),
                    // The TOML fallback catalog carries no data-controls
                    // block. Reporting nil says "unresearched here", which is
                    // true of this path, rather than inventing a posture.
                    dataHandling: nil,
                    protocols: stringArrayOrEmpty(providerTable, key: "protocols"),
                    features: stringArrayOrEmpty(providerTable, key: "features"),
                    caveats: stringArrayOrEmpty(providerTable, key: "caveats")
                )
            )
        }
        return providers.sorted { $0.name < $1.name }
    }

    private static func parseEndpointRegions(_ providerTable: TOMLTable) -> [String: EndpointRegion] {
        guard providerTable.contains(key: "regions"),
              let regionsTable = try? providerTable.table(forKey: "regions") else {
            return [:]
        }
        var regions: [String: EndpointRegion] = [:]
        for id in regionsTable.keys {
            guard let regionTable = try? regionsTable.table(forKey: id),
                  let baseURL = stringOrNil(regionTable, key: "base_url") else {
                continue
            }
            regions[id] = EndpointRegion(
                id: id,
                baseURL: baseURL,
                label: stringOrNil(regionTable, key: "label"),
                sourceURL: stringOrNil(regionTable, key: "source_url"),
                lastVerified: stringOrNil(regionTable, key: "last_verified"),
                notes: stringOrNil(regionTable, key: "notes")
            )
        }
        return regions
    }

    private static func parseModels(root: TOMLTable) -> [ModelEntry] {
        guard root.contains(key: "models"),
              let modelsTable = try? root.table(forKey: "models") else {
            return []
        }
        var entries: [ModelEntry] = []
        for id in modelsTable.keys {
            guard let modelTable = try? modelsTable.table(forKey: id),
                  let name = stringOrNil(modelTable, key: "name"),
                  let provider = stringOrNil(modelTable, key: "provider"),
                  let contextWindow = integerOrNil(modelTable, key: "context_window") else {
                continue
            }
            entries.append(
                ModelEntry(
                    id: id,
                    name: name,
                    displayName: stringOrNil(modelTable, key: "display_name") ?? name,
                    blurb: stringOrNil(modelTable, key: "blurb"),
                    provider: provider,
                    contextWindow: contextWindow,
                    runtimeContextWindow: integerOrNil(modelTable, key: "runtime_context_window"),
                    streamTimeout: doubleOrNil(modelTable, key: "stream_timeout"),
                    rateLimits: parseRateLimits(modelTable),
                    performance: parseServingPerformance(modelTable),
                    capabilities: stringArrayOrEmpty(modelTable, key: "capabilities"),
                    pricing: parsePricing(modelTable),
                    deprecationStatus: stringOrNil(modelTable, key: "deprecation_status") ?? "active",
                    deprecationNote: stringOrNil(modelTable, key: "deprecation_note"),
                    availability: stringOrNil(modelTable, key: "availability") ?? "unknown",
                    qualityTags: stringArrayOrEmpty(modelTable, key: "quality_tags"),
                    family: stringOrNil(modelTable, key: "family") ?? "",
                    lineage: stringOrNil(modelTable, key: "lineage") ?? "",
                    complementaryWith: stringArrayOrEmpty(modelTable, key: "complementary_with"),
                    avoidAsReviewerFor: stringArrayOrEmpty(modelTable, key: "avoid_as_reviewer_for"),
                    // The TOML overlay parser handles host-side overrides;
                    // absent optional fields default to empty / nil.
                    tier: stringOrNil(modelTable, key: "tier") ?? "",
                    openWeight: boolOrNil(modelTable, key: "open_weight"),
                    strengths: stringArrayOrEmpty(modelTable, key: "strengths"),
                    benchmarks: doubleDictOrEmpty(modelTable, key: "benchmarks"),
                    // Local overlays describe private/local models; structured
                    // supersession is honored, but fast-mode tiers come from
                    // the generated catalog rather than host overlays.
                    deprecationSupersededBy: stringOrNil(modelTable, key: "superseded_by"),
                    fastMode: nil,
                    toolPreferredFormat: toolSupportString(modelTable, key: "preferred_format"),
                    toolSupportsNative: toolSupportBool(modelTable, key: "native") ?? false,
                    toolSupportsText: toolSupportBool(modelTable, key: "text") ?? false,
                    toolFormatReliability: toolSupportString(modelTable, key: "parity"),
                    reasoningEffortLevels: stringArrayOrEmpty(
                        modelTable,
                        key: "reasoning_effort_levels"
                    ),
                    logicalModel: stringOrNil(modelTable, key: "logical_model")
                )
            )
        }
        return entries
    }

    private static func parseHealthcheck(_ providerTable: TOMLTable) -> Healthcheck? {
        guard providerTable.contains(key: "healthcheck"),
              let table = try? providerTable.table(forKey: "healthcheck"),
              let method = stringOrNil(table, key: "method") else {
            return nil
        }
        return Healthcheck(
            body: stringOrNil(table, key: "body"),
            method: method,
            path: stringOrNil(table, key: "path"),
            url: stringOrNil(table, key: "url")
        )
    }

    private static func boolOrNil(_ table: TOMLTable, key: String) -> Bool? {
        guard table.contains(key: key),
              let value = try? table.bool(forKey: key) else { return nil }
        return value
    }

    /// Read a string field out of a model row's nested `[tool_support]` table.
    private static func toolSupportString(_ modelTable: TOMLTable, key: String) -> String? {
        guard let table = try? modelTable.table(forKey: "tool_support") else { return nil }
        return stringOrNil(table, key: key)
    }

    /// Read a bool field out of a model row's nested `[tool_support]` table.
    private static func toolSupportBool(_ modelTable: TOMLTable, key: String) -> Bool? {
        guard let table = try? modelTable.table(forKey: "tool_support") else { return nil }
        return boolOrNil(table, key: key)
    }

    private static func doubleDictOrEmpty(_ table: TOMLTable, key: String) -> [String: Double] {
        guard table.contains(key: key),
              let nested = try? table.table(forKey: key) else { return [:] }
        var dict: [String: Double] = [:]
        for k in nested.keys {
            if let v = try? nested.float(forKey: k) {
                dict[k] = v
            } else if let v = try? nested.integer(forKey: k) {
                dict[k] = Double(v)
            }
        }
        return dict
    }

    private static func stringDictOrEmpty(_ table: TOMLTable, key: String) -> [String: String] {
        guard table.contains(key: key),
              let nested = try? table.table(forKey: key) else { return [:] }
        var dict: [String: String] = [:]
        for k in nested.keys {
            if let v = try? nested.string(forKey: k) {
                dict[k] = v
            }
        }
        return dict
    }

    static func integerOrNil(_ table: TOMLTable, key: String) -> Int? {
        guard table.contains(key: key),
              let value = try? table.integer(forKey: key) else { return nil }
        return Int(value)
    }

    static func doubleOrNil(_ table: TOMLTable, key: String) -> Double? {
        guard table.contains(key: key) else { return nil }
        if let value = try? table.float(forKey: key) {
            return value
        }
        if let value = try? table.integer(forKey: key) {
            return Double(value)
        }
        return nil
    }

    private static func parseAliases(root: TOMLTable) -> [Alias] {
        guard root.contains(key: "aliases"),
              let aliasesTable = try? root.table(forKey: "aliases") else {
            return []
        }
        var aliases: [Alias] = []
        for name in aliasesTable.keys {
            guard let aliasTable = try? aliasesTable.table(forKey: name),
                  let id = stringOrNil(aliasTable, key: "id"),
                  let provider = stringOrNil(aliasTable, key: "provider") else {
                continue
            }
            aliases.append(
                Alias(
                    modelID: id,
                    name: name,
                    provider: provider,
                    toolCalling: nil,
                    toolFormat: stringOrNil(aliasTable, key: "tool_format")
                )
            )
        }
        return aliases.sorted { $0.name < $1.name }
    }

    static func stringOrNil(_ table: TOMLTable, key: String) -> String? {
        guard table.contains(key: key) else { return nil }
        return try? table.string(forKey: key)
    }

    private static func stringArrayOrEmpty(_ table: TOMLTable, key: String) -> [String] {
        guard table.contains(key: key),
              let array = try? table.array(forKey: key) else { return [] }
        var result: [String] = []
        for i in 0..<array.count {
            if let str = try? array.string(atIndex: i) {
                result.append(str)
            }
        }
        return result
    }

    /// TOML `auth_env` may be either a scalar string ("ANTHROPIC_API_KEY") or
    /// a string array (["HF_TOKEN", "HUGGINGFACE_API_KEY"]).
    private static func stringOrStringArray(_ table: TOMLTable, key: String) -> [String] {
        guard table.contains(key: key) else { return [] }
        if let scalar = try? table.string(forKey: key) {
            return [scalar]
        }
        return stringArrayOrEmpty(table, key: key)
    }
}
