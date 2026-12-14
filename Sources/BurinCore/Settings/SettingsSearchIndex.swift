//
//  SettingsSearchIndex.swift
//  BurinCore
//
//  Local, ranked settings search over the declarative settings registry.
//  Never sends queries, names, or values to a remote model.
//

import Foundation

/// A navigable Settings destination. Some destinations, such as credential
/// fields, do not correspond to a persisted setting with a default value.
public struct SettingsSearchItem: Equatable, Sendable {
    public let rowID: String
    public let category: SettingCategory
    public let section: String
    public let title: String
    public let help: String
    public let keywords: [String]
    public let synonyms: [String]
    public let valueLabels: [String]

    public var breadcrumb: String { category.breadcrumb(section: section) }

    public init(
        rowID: String, category: SettingCategory, section: String, title: String,
        help: String = "", keywords: [String] = [], synonyms: [String] = [], valueLabels: [String] = []
    ) {
        self.rowID = rowID
        self.category = category
        self.section = section
        self.title = title
        self.help = help
        self.keywords = keywords
        self.synonyms = synonyms
        self.valueLabels = valueLabels
    }

    public init(descriptor: SettingDescriptor) {
        self.init(rowID: descriptor.rowID, category: descriptor.category, section: descriptor.section,
                  title: descriptor.title, help: descriptor.help, keywords: descriptor.keywords,
                  synonyms: descriptor.synonyms, valueLabels: descriptor.valueLabels)
    }
}

public struct SettingsSearchHit: Equatable, Sendable {
    public let item: SettingsSearchItem
    public let score: Int

    public var rowID: String { item.rowID }
    public var title: String { item.title }
    public var breadcrumb: String { item.breadcrumb }
    public var help: String { item.help }

    public init(item: SettingsSearchItem, score: Int) {
        self.item = item
        self.score = score
    }
}

public struct SettingsSearchIndex: Sendable {
    private let items: [SettingsSearchItem]

    public init(descriptors: [SettingDescriptor] = SettingsRegistry.all, additionalItems: [SettingsSearchItem] = []) {
        self.items = descriptors.map(SettingsSearchItem.init(descriptor:)) + additionalItems
    }

    /// Ranked destinations. Empty / whitespace queries return `[]`.
    public func search(_ query: String) -> [SettingsSearchHit] {
        let tokens = Self.tokens(from: query)
        guard !tokens.isEmpty else { return [] }

        var hits: [SettingsSearchHit] = []
        hits.reserveCapacity(items.count)

        for item in items {
            guard let score = Self.score(item: item, tokens: tokens) else {
                continue
            }
            hits.append(SettingsSearchHit(item: item, score: score))
        }

        return hits.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.item.title != rhs.item.title {
                return lhs.item.title.localizedCaseInsensitiveCompare(rhs.item.title) == .orderedAscending
            }
            return lhs.item.rowID < rhs.item.rowID
        }
    }

    private static func score(item: SettingsSearchItem, tokens: [String]) -> Int? {
        let title = normalized(item.title)
        let help = normalized(item.help)
        let section = normalized(item.section)
        let category = normalized(item.category.displayName)
        let key = normalized(item.rowID)
        let keywords = normalized(item.keywords.joined(separator: " "))
        let synonyms = normalized(item.synonyms.joined(separator: " "))
        let valueLabels = normalized(item.valueLabels.joined(separator: " "))
        let breadcrumb = normalized(item.breadcrumb)

        let haystack = [
            key, title, help, section, category, breadcrumb, keywords, synonyms, valueLabels
        ].joined(separator: " ")

        guard tokens.allSatisfy({ haystack.contains($0) }) else {
            return nil
        }

        var score = 0
        let joinedQuery = tokens.joined(separator: " ")

        if title == joinedQuery {
            score += 10_000
        } else if title.hasPrefix(joinedQuery) {
            score += 8_000
        } else if tokens.allSatisfy({ title.split(separator: " ").contains(Substring($0)) }) {
            score += 6_500
        } else if tokens.allSatisfy({ title.contains($0) }) {
            score += 5_000
        }

        for token in tokens {
            if item.valueLabels.contains(where: { normalized($0) == token }) {
                score += 4_500
            } else if valueLabels.split(separator: " ").contains(Substring(token)) {
                score += 3_200
            } else if valueLabels.contains(token) {
                score += 2_400
            }

            if item.synonyms.contains(where: { normalized($0) == token || normalized($0) == joinedQuery }) {
                score += 3_800
            } else if synonyms.contains(token) {
                score += 2_200
            }

            if keywords.contains(token) {
                score += 1_600
            }
            if help.contains(token) {
                score += 900
            }
            if section.contains(token) || category.contains(token) {
                score += 700
            }
            if key.contains(token) {
                score += 500
            }
        }

        // Prefer shorter, more specific titles when scores tie on weak matches.
        score += max(0, 120 - title.count)

        return score
    }

    private static func tokens(from text: String) -> [String] {
        normalized(text)
            .split(separator: " ")
            .map(String.init)
    }

    private static func normalized(_ text: String) -> String {
        let camelSplit = text.replacingOccurrences(
            of: "([a-z0-9])([A-Z])",
            with: "$1 $2",
            options: .regularExpression
        )
        // Fold accents before tokenizing and retain letters from every script.
        return camelSplit
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "[^\\p{L}\\p{N}]+", with: " ", options: .regularExpression)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
