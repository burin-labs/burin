//
//  MarkdownPlanLinkCatalog.swift
//  BurinApp
//
//  Local link candidates for editable markdown plans.
//

import Foundation
import BurinCore
import BurinServices
import CanvasCore
import CollaborationEngine

enum MarkdownPlanLinkCatalog {
    static func candidates(projectRoot: String, limit: Int = 30) -> [MarkdownPlanLink] {
        let root = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty else { return [] }
        var links: [MarkdownPlanLink] = []
        links.append(contentsOf: ticketLinks(projectRoot: root))
        links.append(contentsOf: canvasLinks(projectRoot: root))
        links.append(contentsOf: pageLinks(projectRoot: root))
        return Array(links.prefix(limit))
    }

    static func search(projectRoot: String, query: String, limit: Int = 10) -> [MarkdownPlanLink] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let links = candidates(projectRoot: projectRoot, limit: 100)
        guard !normalized.isEmpty else {
            return Array(links.prefix(limit))
        }
        return links
            .map { link in (link: link, score: score(link, query: normalized)) }
            .filter { $0.score > 0 }
            .sorted { lhs, rhs in
                if lhs.score == rhs.score {
                    return lhs.link.title < rhs.link.title
                }
                return lhs.score > rhs.score
            }
            .prefix(limit)
            .map(\.link)
    }

    private static func ticketLinks(projectRoot: String) -> [MarkdownPlanLink] {
        guard let store = try? DashboardStore(projectRoot: projectRoot),
              let document = store.load().document else {
            return []
        }
        return document.sections.flatMap(\.cards).compactMap { card in
            guard case .task(let task) = card.content else { return nil }
            return MarkdownPlanLink(
                kind: .ticket,
                title: task.title,
                uri: "burin://ticket/\(card.id)",
                detail: task.status.rawValue
            )
        }
    }

    private static func canvasLinks(projectRoot: String) -> [MarkdownPlanLink] {
        CanvasStore(projectRoot: projectRoot, siteId: SiteID.generate())
            .listCanvases()
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { meta in
                MarkdownPlanLink(
                    kind: .canvas,
                    title: meta.name,
                    uri: "burin://canvas/\(meta.id)",
                    detail: meta.associatedPath
                )
            }
    }

    private static func pageLinks(projectRoot: String) -> [MarkdownPlanLink] {
        MarkdownPlanStore(projectRoot: URL(fileURLWithPath: projectRoot, isDirectory: true))
            .list(limit: 20)
            .map { document in
                MarkdownPlanLink(
                    kind: .page,
                    title: document.title,
                    uri: "burin://plan/\(document.id)",
                    detail: document.richness.displayTitle
                )
            }
    }

    private static func score(_ link: MarkdownPlanLink, query: String) -> Int {
        let haystack = [
            link.title,
            link.uri,
            link.detail ?? "",
            link.kind.rawValue
        ]
        .joined(separator: " ")
        .lowercased()
        if haystack == query { return 100 }
        if haystack.hasPrefix(query) { return 80 }
        if haystack.contains(query) { return 60 }
        return query.split(separator: " ").allSatisfy { haystack.contains($0) } ? 40 : 0
    }
}
